import { Observable, firstValueFrom } from 'rxjs';

/** Suffix appended by Facet.app WKWebView (`configuration.applicationNameForUserAgent`). */
export const FACET_MAC_WEBVIEW_UA = 'FacetMacWebView';

export function facetUsesMacWebView(): boolean {
  if (typeof window === 'undefined') return false;
  const flagged = (window as unknown as { __FACET_MAC_WEBVIEW__?: boolean }).__FACET_MAC_WEBVIEW__ === true;
  return flagged || (typeof navigator !== 'undefined' && navigator.userAgent.includes(FACET_MAC_WEBVIEW_UA));
}

/** Viewer strings for the WKWebView bridges. All native message handlers live in this module. */
export const MAC_BATCH_UNAVAILABLE_KEY = 'gallery.selection.mac_batch_unavailable';
export const MAC_SAVE_FAILED_KEY = 'gallery.selection.mac_save_failed';

const MAC_DOWNLOAD_FALLBACK: Record<string, string> = {
  [MAC_BATCH_UNAVAILABLE_KEY]:
    'Grouped download is unavailable in this Facet window. Quit Facet, rebuild the app, and open it again.',
  [MAC_SAVE_FAILED_KEY]:
    'Facet could not save “{filename}”. Try again, or reopen Facet after updating the app.',
};

type MacDownloadTranslator = (key: string, vars?: Record<string, string | number>) => string;
let macDownloadTranslator: MacDownloadTranslator | null = null;

/** Called once translations are loaded so alerts follow the viewer language. */
export function setMacDownloadTranslator(translator: MacDownloadTranslator | null): void {
  macDownloadTranslator = translator;
}

export function macDownloadMessage(key: string, vars?: Record<string, string | number>): string {
  const translated = macDownloadTranslator?.(key, vars);
  let text = translated && translated !== key ? translated : (MAC_DOWNLOAD_FALLBACK[key] ?? key);
  if ((!translated || translated === key) && vars) {
    for (const [name, value] of Object.entries(vars)) {
      text = text.replaceAll(`{${name}}`, () => String(value));
    }
  }
  return text;
}

/**
 * Same-origin file download for Facet.app: loads the API URL in a hidden iframe so
 * WKWebView can promote the response to `WKDownload` (blob + synthetic `<a download>` is
 * unreliable and can fire frame-load-interrupted errors on the main web view).
 */
export interface MacWebViewDownloadItem {
  url: string;
  filename: string;
}

/** Lot (≥2) : un dossier via la coquille macOS ; auth = cookies WKWebView (WKDownload) ; snack Angular omis. */
export function triggerMacWebViewBatchDownload(items: MacWebViewDownloadItem[]): boolean {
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
    bridge.postMessage({ items: payload });
    console.info('FACET_MAC batch: postMessage', { count: payload.length });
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
      window.alert(macDownloadMessage(MAC_SAVE_FAILED_KEY, { filename }));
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

export interface DownloadFileOptions {
  /** When set in Facet.app, use native WKDownload via iframe instead of `fetch` + blob. */
  directUrl?: string;
}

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