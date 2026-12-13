// Cloud Photo Gallery - browser front end
// Sign-in: Microsoft Entra ID (MSAL.js) · API: Azure Container Apps · Files: AWS S3 (presigned URLs)
// Analytics: Google Analytics 4 with custom events (login, upload_photo, delete_photo)

const cfg = window.APP_CONFIG || {};
const apiBase = String(cfg.apiBaseUrl || "").replace(/\/+$/, "");
const apiScope = `api://${cfg.clientId}/access_as_user`;

const $ = (id) => document.getElementById(id);
const ui = {
  signIn: $("sign-in"),
  signOut: $("sign-out"),
  userName: $("user-name"),
  welcome: $("welcome"),
  app: $("app"),
  form: $("upload-form"),
  title: $("title"),
  file: $("file"),
  uploadBtn: $("upload-btn"),
  refresh: $("refresh"),
  gallery: $("gallery"),
  empty: $("empty"),
  status: $("status"),
  health: $("api-health"),
};

// ---------------------------------------------------------------------------
// Google Analytics 4
// ---------------------------------------------------------------------------

function initAnalytics(measurementId) {
  if (!measurementId) return;
  const script = document.createElement("script");
  script.async = true;
  script.src = `https://www.googletagmanager.com/gtag/js?id=${encodeURIComponent(measurementId)}`;
  document.head.appendChild(script);
  window.dataLayer = window.dataLayer || [];
  window.gtag = function gtag() {
    window.dataLayer.push(arguments);
  };
  window.gtag("js", new Date());
  window.gtag("config", measurementId);
}

function track(eventName, params = {}) {
  if (typeof window.gtag === "function") window.gtag("event", eventName, params);
  console.log("[ga4]", eventName, params);
}

// ---------------------------------------------------------------------------
// UI helpers
// ---------------------------------------------------------------------------

function setStatus(message, kind = "info") {
  ui.status.textContent = message || "";
  ui.status.dataset.kind = kind;
}

function formatSize(bytes) {
  if (bytes == null) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / 1024 / 1024).toFixed(2)} MB`;
}

function escapeHtml(text) {
  return String(text ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
}

// ---------------------------------------------------------------------------
// Authentication (Microsoft Entra ID)
// ---------------------------------------------------------------------------

async function loadMsal() {
  const sources = [
    "https://cdn.jsdelivr.net/npm/@azure/msal-browser@4/+esm",
    "https://esm.sh/@azure/msal-browser@4",
  ];
  for (const src of sources) {
    try {
      return await import(src);
    } catch (err) {
      console.warn("Could not load MSAL from", src, err);
    }
  }
  throw new Error("Could not load the Microsoft sign-in library");
}

let msal;
let msalLib;
let account = null;

async function initAuth() {
  msalLib = await loadMsal();
  msal = new msalLib.PublicClientApplication({
    auth: {
      clientId: cfg.clientId,
      authority: `https://login.microsoftonline.com/${cfg.tenantId}`,
      redirectUri: `${window.location.origin}/`,
    },
    cache: { cacheLocation: "sessionStorage" },
  });
  await msal.initialize();

  const result = await msal.handleRedirectPromise();
  if (result?.account) {
    account = result.account;
    track("login", { method: "entra_id" });
  } else {
    account = msal.getAllAccounts()[0] || null;
  }
  if (account) msal.setActiveAccount(account);
}

async function getToken() {
  const request = { scopes: [apiScope], account };
  try {
    const result = await msal.acquireTokenSilent(request);
    return result.accessToken;
  } catch (err) {
    if (err instanceof msalLib.InteractionRequiredAuthError) {
      await msal.acquireTokenRedirect(request);
      return new Promise(() => {}); // the page is redirecting
    }
    throw err;
  }
}

// ---------------------------------------------------------------------------
// API calls
// ---------------------------------------------------------------------------

async function api(path, options = {}) {
  const token = await getToken();
  const response = await fetch(`${apiBase}${path}`, {
    ...options,
    headers: {
      Authorization: `Bearer ${token}`,
      ...(options.body ? { "Content-Type": "application/json" } : {}),
      ...(options.headers || {}),
    },
  });
  if (response.status === 204) return null;
  const data = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error(data.error || `API error ${response.status}`);
  return data;
}

async function checkHealth() {
  try {
    const response = await fetch(`${apiBase}/api/health`);
    const data = await response.json();
    ui.health.textContent = `API: ${data.status} · ${data.runsOn} → ${data.dataOn}`;
  } catch {
    ui.health.textContent = "API: unreachable";
  }
}

// ---------------------------------------------------------------------------
// Gallery
// ---------------------------------------------------------------------------

function renderPhotos(photos) {
  ui.empty.hidden = photos.length > 0;
  ui.gallery.innerHTML = photos
    .map((p) => {
      const image = p.viewUrl
        ? `<img src="${escapeHtml(p.viewUrl)}" alt="${escapeHtml(p.title)}" loading="lazy" />`
        : `<div class="placeholder">⏳ Processing…</div>`;
      const badge = p.status === "processed" ? "badge ok" : "badge wait";
      return `
        <article class="photo">
          ${image}
          <div class="meta">
            <strong>${escapeHtml(p.title)}</strong>
            <span class="${badge}">${escapeHtml(p.status)}</span>
          </div>
          <div class="meta small">
            <span>${escapeHtml(formatSize(p.sizeBytes))}</span>
            <span>${new Date(p.createdAt).toLocaleString()}</span>
          </div>
          <button class="btn small danger" data-delete="${escapeHtml(p.photoId)}">Delete</button>
        </article>`;
    })
    .join("");
}

async function loadPhotos() {
  const data = await api("/api/photos");
  renderPhotos(data.photos);
  return data.photos;
}

async function waitForProcessing(photoId) {
  for (let attempt = 0; attempt < 8; attempt++) {
    await new Promise((r) => setTimeout(r, 2000));
    const photos = await loadPhotos();
    const photo = photos.find((p) => p.photoId === photoId);
    if (photo?.status === "processed") {
      setStatus("✅ Uploaded and processed by AWS Lambda.", "ok");
      return;
    }
  }
  setStatus("Upload done. Processing is taking longer than usual, press Refresh in a moment.", "info");
}

async function handleUpload(event) {
  event.preventDefault();
  const file = ui.file.files[0];
  if (!file) return setStatus("Choose an image first.", "error");
  if (file.size > 5 * 1024 * 1024) return setStatus("Max file size is 5 MB.", "error");

  ui.uploadBtn.disabled = true;
  try {
    setStatus("Requesting an upload URL from the API…");
    const created = await api("/api/photos", {
      method: "POST",
      body: JSON.stringify({
        title: ui.title.value,
        fileName: file.name,
        contentType: file.type,
        sizeBytes: file.size,
      }),
    });

    setStatus("Uploading to the private S3 bucket…");
    const put = await fetch(created.uploadUrl, {
      method: "PUT",
      headers: { "Content-Type": file.type },
      body: file,
    });
    if (!put.ok) throw new Error(`S3 upload failed (${put.status})`);

    track("upload_photo", {
      file_type: file.type,
      file_size_kb: Math.round(file.size / 1024),
    });

    ui.form.reset();
    setStatus("Uploaded. Waiting for the Lambda function to process it…");
    await loadPhotos();
    await waitForProcessing(created.photoId);
  } catch (err) {
    console.error(err);
    setStatus(`❌ ${err.message}`, "error");
  } finally {
    ui.uploadBtn.disabled = false;
  }
}

async function handleGalleryClick(event) {
  const id = event.target?.dataset?.delete;
  if (!id) return;
  try {
    setStatus("Deleting…");
    await api(`/api/photos/${id}`, { method: "DELETE" });
    track("delete_photo");
    await loadPhotos();
    setStatus("Deleted.", "ok");
  } catch (err) {
    setStatus(`❌ ${err.message}`, "error");
  }
}

// ---------------------------------------------------------------------------
// Start
// ---------------------------------------------------------------------------

async function main() {
  initAnalytics(cfg.gaMeasurementId);
  checkHealth();

  if (!cfg.clientId || !cfg.tenantId || !apiBase) {
    setStatus("config.js is missing. It is generated by the deploy workflow.", "error");
    return;
  }

  try {
    await initAuth();
  } catch (err) {
    console.error(err);
    setStatus(`❌ Sign-in setup failed: ${err.message}`, "error");
    return;
  }

  ui.signIn.addEventListener("click", () => msal.loginRedirect({ scopes: ["openid", "profile", apiScope] }));
  ui.signOut.addEventListener("click", () => msal.logoutRedirect({ account }));
  ui.form.addEventListener("submit", handleUpload);
  ui.refresh.addEventListener("click", () => loadPhotos().catch((err) => setStatus(`❌ ${err.message}`, "error")));
  ui.gallery.addEventListener("click", handleGalleryClick);

  if (!account) {
    ui.signIn.hidden = false;
    ui.welcome.hidden = false;
    return;
  }

  ui.userName.textContent = account.name || account.username;
  ui.signOut.hidden = false;
  ui.app.hidden = false;

  try {
    setStatus("Loading your photos…");
    await loadPhotos();
    setStatus("");
  } catch (err) {
    setStatus(`❌ ${err.message}`, "error");
  }
}

main();
