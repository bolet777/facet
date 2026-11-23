import { Observable, firstValueFrom } from 'rxjs';

/** Suffix appended by Facet.app WKWebView (`configuration.applicationNameForUserAgent`). */
export const FACET_MAC_WEBVIEW_UA = 'FacetMacWebView';

export function facetUsesMacWebView(): boolean {
  if (typeof window === 'undefined') return false;
  const flagged = (window as unknown as { __FACET_MAC_WEBVIEW__?: boolean }).__FACET_MAC_WEBVIEW__ === true;
  return flagged || (typeof navigator !== 'undefined' && navigator.userAgent.includes(FACET_MAC_WEBVIEW_UA));
}

/**
 * Same-origin file download for Facet.app: loads the API URL in a hidden iframe so
 * WKWebView can promote the response to `WKDownload` (blob + synthetic `<a download>` is
 * unreliable and can fire frame-load-interrupted errors on the main web view).
 */
export type MacWebViewDownloadItem = { url: string; filename: string };

export type MacWebViewBatchOptions = {
  /** Same Bearer the Angular interceptor would send (URLSession n’a pas le header en mémoire). */
  bearer?: string | null;
};

/** Lot (≥2) : un dossier via la coquille macOS ; le snack Angular est omis. */
export function triggerMacWebViewBatchDownload(
  items: MacWebViewDownloadItem[],
  options?: MacWebViewBatchOptions,
): boolean {
  const bridge = (
    window as unknown as { webkit?: { messageHandlers?: Record<string, { postMessage: (body: unknown) => void }> } }
  ).webkit?.messageHandlers?.['facetBatchDownload'];
  if (!bridge) {
    console.warn('FACET_MAC batch: facetBatchDownload bridge missing');
    return false;
  }
  const payload = items.map(item => ({
    url: item.url.startsWith('http') ? item.url : new URL(item.url, window.location.origin).href,
    filename: item.filename,
  }));
  try {
    const body: { items: typeof payload; bearer?: string } = { items: payload };
    const bearer = options?.bearer?.trim();
    if (bearer) body.bearer = bearer;
    bridge.postMessage(body);
    console.info('FACET_MAC batch: postMessage', { count: payload.length, hasBearer: !!bearer });
    return true;
  } catch (err) {
    console.warn('FACET_MAC batch: postMessage failed', err);
    return false;
  }
}

export function triggerMacWebViewDownload(url: string): void {
  const absolute = url.startsWith('http') ? url : new URL(url, window.location.origin).href;
  const iframe = document.createElement('iframe');
  iframe.style.cssText = 'display:none;width:0;height:0;border:0';
  iframe.setAttribute('aria-hidden', 'true');
  iframe.src = absolute;
  document.body.appendChild(iframe);
  window.setTimeout(() => {
    iframe.remove();
  }, 120_000);
}

/** Save an in-memory `Blob` as a client-side file download. */
export function downloadBlob(blob: Blob, filename: string): void {
  if (facetUsesMacWebView()) {
    void saveBlobInMacWebView(blob, filename).catch(() => {
      window.alert(
        `Facet n’a pas pu enregistrer « ${filename} ». Réessayez ou rouvrez Facet après une mise à jour de l’application.`,
      );
    });
    return;
  }
  const blobUrl = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = blobUrl;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  URL.revokeObjectURL(blobUrl);
}

/** Client-built files (CSV, manifest JSON) — WebKit bridge, not blob: navigation. */
function saveBlobInMacWebView(blob: Blob, filename: string): Promise<void> {
  const bridge = (
    window as unknown as { webkit?: { messageHandlers?: Record<string, { postMessage: (body: unknown) => void }> } }
  ).webkit?.messageHandlers?.['facetSaveBlob'];
  if (!bridge) {
    return Promise.reject(new Error('facetSaveBlob bridge missing'));
  }
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      const dataUrl = reader.result;
      if (typeof dataUrl !== 'string') {
        reject(new Error('readAsDataURL failed'));
        return;
      }
      const comma = dataUrl.indexOf(',');
      const base64 = comma >= 0 ? dataUrl.slice(comma + 1) : '';
      if (!base64) {
        reject(new Error('empty blob'));
        return;
      }
      bridge.postMessage({ filename, base64 });
      resolve();
    };
    reader.onerror = () => reject(reader.error ?? new Error('FileReader error'));
    reader.readAsDataURL(blob);
  });
}

export type DownloadFileOptions = {
  /** When set in Facet.app, use native WKDownload via iframe instead of `fetch` + blob. */
  directUrl?: string;
};

/** Fetch one file and save it as `filename`; rejects, saving nothing, when the fetch fails. */
export async function downloadFile(
  blob$: Observable<Blob>,
  filename: string,
  options?: DownloadFileOptions,
): Promise<void> {
  if (options?.directUrl && facetUsesMacWebView()) {
    triggerMacWebViewDownload(options.directUrl);
    return;
  }
  downloadBlob(await firstValueFrom(blob$), filename);
}