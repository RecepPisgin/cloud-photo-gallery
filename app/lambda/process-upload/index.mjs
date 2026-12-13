// AWS Lambda: runs when a photo lands in the private S3 bucket (S3 ObjectCreated event).
// It reads the object's metadata and marks the photo as processed in DynamoDB.
// The AWS SDK v3 is included in the Lambda Node.js runtime, so there are no dependencies.

import { S3Client, HeadObjectCommand } from "@aws-sdk/client-s3";
import { DynamoDBClient, UpdateItemCommand } from "@aws-sdk/client-dynamodb";

const s3 = new S3Client({});
const dynamo = new DynamoDBClient({});
const TABLE_NAME = process.env.TABLE_NAME;

export const handler = async (event) => {
  const records = event.Records || [];
  console.log(JSON.stringify({ msg: "received S3 event", records: records.length }));

  for (const record of records) {
    const bucket = record.s3.bucket.name;
    const key = decodeURIComponent(record.s3.object.key.replace(/\+/g, " "));

    // Expected key: uploads/{userId}/{photoId}/{fileName}
    const parts = key.split("/");
    if (parts.length < 4 || parts[0] !== "uploads") {
      console.log(JSON.stringify({ msg: "skipping unexpected key", key }));
      continue;
    }
    const [, userId, photoId] = parts;

    const head = await s3.send(new HeadObjectCommand({ Bucket: bucket, Key: key }));

    try {
      await dynamo.send(
        new UpdateItemCommand({
          TableName: TABLE_NAME,
          Key: { userId: { S: userId }, photoId: { S: photoId } },
          ConditionExpression: "attribute_exists(photoId)",
          UpdateExpression: "SET #status = :status, sizeBytes = :size, contentType = :type, processedAt = :at",
          ExpressionAttributeNames: { "#status": "status" },
          ExpressionAttributeValues: {
            ":status": { S: "processed" },
            ":size": { N: String(head.ContentLength ?? 0) },
            ":type": { S: head.ContentType || "application/octet-stream" },
            ":at": { S: new Date().toISOString() },
          },
        }),
      );
      console.log(JSON.stringify({ msg: "photo processed", userId, photoId, sizeBytes: head.ContentLength }));
    } catch (err) {
      if (err.name === "ConditionalCheckFailedException") {
        console.log(JSON.stringify({ msg: "no metadata row for upload, ignoring", key }));
        continue;
      }
      throw err;
    }
  }

  return { processed: records.length };
};
