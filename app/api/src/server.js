// Photo Gallery API
// Runs on Azure Container Apps, validates Microsoft Entra ID tokens and
// stores data on AWS (DynamoDB for metadata, S3 for the photo files).

import http from "node:http";
import { randomUUID } from "node:crypto";
import { createRemoteJWKSet, jwtVerify } from "jose";
import {
  DynamoDBClient,
  PutItemCommand,
  GetItemCommand,
  QueryCommand,
  DeleteItemCommand,
} from "@aws-sdk/client-dynamodb";
import {
  S3Client,
  PutObjectCommand,
  GetObjectCommand,
  DeleteObjectCommand,
} from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";

const config = {
  port: Number(process.env.PORT || 80),
  region: process.env.AWS_REGION || "eu-north-1",
  table: process.env.TABLE_NAME,
  bucket: process.env.BUCKET_NAME,
  tenantId: process.env.ENTRA_TENANT_ID,
  clientId: process.env.ENTRA_CLIENT_ID,
  allowedOrigins: [process.env.ALLOWED_ORIGIN, "http://localhost:5500"].filter(Boolean),
};

const REQUIRED_SCOPE = "access_as_user";
const MAX_UPLOAD_BYTES = 5 * 1024 * 1024;

const missing = ["table", "bucket", "tenantId", "clientId"].filter((k) => !config[k]);
if (missing.length) {
  console.warn(`[startup] missing configuration: ${missing.join(", ")}`);
}

// AWS SDK reads AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY from the environment.
// In Azure these come from Key Vault references, never from code or plain settings.
const dynamo = new DynamoDBClient({ region: config.region });
const s3 = new S3Client({
  region: config.region,
  // Browser uploads with presigned URLs break if the SDK adds checksum parameters.
  requestChecksumCalculation: "WHEN_REQUIRED",
  responseChecksumValidation: "WHEN_REQUIRED",
});

const jwks = config.tenantId
  ? createRemoteJWKSet(new URL(`https://login.microsoftonline.com/${config.tenantId}/discovery/v2.0/keys`))
  : null;

class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

function corsHeaders(req) {
  const origin = req.headers.origin;
  const allowed = origin && config.allowedOrigins.includes(origin) ? origin : config.allowedOrigins[0] || "*";
  return {
    "Access-Control-Allow-Origin": allowed,
    "Access-Control-Allow-Methods": "GET,POST,DELETE,OPTIONS",
    "Access-Control-Allow-Headers": "Authorization,Content-Type",
    "Access-Control-Max-Age": "600",
    Vary: "Origin",
  };
}

function send(req, res, status, body) {
  res.writeHead(status, { "Content-Type": "application/json; charset=utf-8", ...corsHeaders(req) });
  res.end(body === undefined ? "" : JSON.stringify(body));
}

async function readJson(req) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > 10 * 1024) throw new HttpError(413, "Request body too large");
    chunks.push(chunk);
  }
  if (!chunks.length) return {};
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw new HttpError(400, "Invalid JSON body");
  }
}

async function authenticate(req) {
  if (!jwks || !config.clientId) throw new HttpError(500, "Authentication is not configured");
  const match = /^Bearer\s+(.+)$/i.exec(req.headers.authorization || "");
  if (!match) throw new HttpError(401, "Missing bearer token");

  let payload;
  try {
    ({ payload } = await jwtVerify(match[1], jwks, {
      issuer: `https://login.microsoftonline.com/${config.tenantId}/v2.0`,
      audience: [config.clientId, `api://${config.clientId}`],
    }));
  } catch (err) {
    throw new HttpError(401, `Invalid token: ${err.code || err.message}`);
  }

  const scopes = String(payload.scp || "").split(" ");
  if (!scopes.includes(REQUIRED_SCOPE)) throw new HttpError(403, `Token is missing the ${REQUIRED_SCOPE} scope`);
  if (!payload.oid) throw new HttpError(401, "Token has no oid claim");

  return {
    userId: payload.oid,
    name: payload.name || payload.preferred_username || "user",
  };
}

function safeFileName(name) {
  const cleaned = String(name || "photo")
    .normalize("NFKD")
    .replace(/[^\w.-]+/g, "_")
    .replace(/_+/g, "_")
    .slice(-80);
  return cleaned || "photo";
}

function itemToPhoto(item) {
  return {
    photoId: item.photoId?.S,
    title: item.title?.S,
    fileName: item.fileName?.S,
    contentType: item.contentType?.S,
    status: item.status?.S,
    sizeBytes: item.sizeBytes ? Number(item.sizeBytes.N) : null,
    createdAt: item.createdAt?.S,
    processedAt: item.processedAt?.S || null,
    s3Key: item.s3Key?.S,
  };
}

// ---------------------------------------------------------------------------
// Route handlers
// ---------------------------------------------------------------------------

async function listPhotos(user) {
  const result = await dynamo.send(
    new QueryCommand({
      TableName: config.table,
      KeyConditionExpression: "userId = :u",
      ExpressionAttributeValues: { ":u": { S: user.userId } },
    }),
  );

  const photos = (result.Items || []).map(itemToPhoto);
  photos.sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)));

  return Promise.all(
    photos.map(async (photo) => {
      const viewUrl =
        photo.status === "processed"
          ? await getSignedUrl(s3, new GetObjectCommand({ Bucket: config.bucket, Key: photo.s3Key }), {
              expiresIn: 900,
            })
          : null;
      const { s3Key, ...rest } = photo;
      return { ...rest, viewUrl };
    }),
  );
}

async function createPhoto(user, body) {
  const contentType = String(body.contentType || "");
  if (!/^image\/(png|jpe?g|gif|webp)$/i.test(contentType)) {
    throw new HttpError(400, "Only PNG, JPEG, GIF or WEBP images are allowed");
  }
  const sizeBytes = Number(body.sizeBytes || 0);
  if (sizeBytes > MAX_UPLOAD_BYTES) throw new HttpError(400, "Max file size is 5 MB");

  const title = String(body.title || "").trim().slice(0, 100) || "Untitled";
  const fileName = safeFileName(body.fileName);
  const photoId = randomUUID();
  const s3Key = `uploads/${user.userId}/${photoId}/${fileName}`;
  const createdAt = new Date().toISOString();

  await dynamo.send(
    new PutItemCommand({
      TableName: config.table,
      Item: {
        userId: { S: user.userId },
        photoId: { S: photoId },
        title: { S: title },
        fileName: { S: fileName },
        contentType: { S: contentType },
        s3Key: { S: s3Key },
        status: { S: "pending" },
        createdAt: { S: createdAt },
      },
    }),
  );

  const uploadUrl = await getSignedUrl(
    s3,
    new PutObjectCommand({ Bucket: config.bucket, Key: s3Key, ContentType: contentType }),
    { expiresIn: 300 },
  );

  return { photoId, uploadUrl, status: "pending", createdAt };
}

async function deletePhoto(user, photoId) {
  const key = { userId: { S: user.userId }, photoId: { S: photoId } };
  const existing = await dynamo.send(new GetItemCommand({ TableName: config.table, Key: key }));
  if (!existing.Item) throw new HttpError(404, "Photo not found");

  const s3Key = existing.Item.s3Key?.S;
  if (s3Key) await s3.send(new DeleteObjectCommand({ Bucket: config.bucket, Key: s3Key }));
  await dynamo.send(new DeleteItemCommand({ TableName: config.table, Key: key }));
}

// ---------------------------------------------------------------------------
// HTTP server
// ---------------------------------------------------------------------------

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, "http://localhost");
  const path = url.pathname.replace(/\/+$/, "") || "/";
  const started = Date.now();

  try {
    if (req.method === "OPTIONS") {
      res.writeHead(204, corsHeaders(req));
      return res.end();
    }

    if (req.method === "GET" && (path === "/" || path === "/api/health")) {
      return send(req, res, 200, {
        status: "ok",
        service: "photo-gallery-api",
        runsOn: "Azure Container Apps",
        dataOn: `AWS ${config.region} (DynamoDB + S3)`,
        configured: missing.length === 0,
        time: new Date().toISOString(),
      });
    }

    if (req.method === "GET" && path === "/api/me") {
      const user = await authenticate(req);
      return send(req, res, 200, user);
    }

    if (req.method === "GET" && path === "/api/photos") {
      const user = await authenticate(req);
      return send(req, res, 200, { photos: await listPhotos(user) });
    }

    if (req.method === "POST" && path === "/api/photos") {
      const user = await authenticate(req);
      const body = await readJson(req);
      return send(req, res, 201, await createPhoto(user, body));
    }

    const deleteMatch = /^\/api\/photos\/([0-9a-f-]{36})$/i.exec(path);
    if (req.method === "DELETE" && deleteMatch) {
      const user = await authenticate(req);
      await deletePhoto(user, deleteMatch[1]);
      return send(req, res, 204);
    }

    throw new HttpError(404, "Not found");
  } catch (err) {
    const status = err.status || 500;
    if (status >= 500) console.error(err);
    return send(req, res, status, { error: status >= 500 && !err.status ? "Internal server error" : err.message });
  } finally {
    console.log(`${req.method} ${path} ${res.statusCode} ${Date.now() - started}ms`);
  }
});

server.listen(config.port, () => {
  console.log(`photo-gallery-api listening on port ${config.port}`);
});
