import { ChangeDetectionStrategy, Component, DestroyRef, computed, effect, inject, signal } from '@angular/core';
import { MatButtonModule } from '@angular/material/button';
import { firstValueFrom } from 'rxjs';
import { ApiService } from '../../core/services/api.service';
import { AuthService } from '../../core/services/auth.service';
import { I18nService } from '../../core/services/i18n.service';
import { I18N } from '../../core/i18n/keys';
import { TranslatePipe } from '../../shared/pipes/translate.pipe';

interface SyncCatalog { id: string; label: string }
interface SyncPreview {
  catalog_id: string;
  would_add: number;
  would_keep: number;
  would_remove: number;
  photos: number;
  definitions: number;
  excluded_assignments: number;
}
interface SyncJob {
  job_id: string;
  phase: 'importing' | 'done' | 'error';
  added?: number | null;
  kept?: number | null;
  error?: string | null;
}
interface SyncReceipt {
  catalog_id: string;
  last_success_at: string | null;
  added: number;
  kept: number;
}

/**
 * Preview, confirm, then add digiKam tag assignments. The catalog and the
 * image files are not written. AI tags and manual tags stay in their own tables.
 */
@Component({
  selector: 'app-digikam-sync-button',
  standalone: true,
  changeDetection: ChangeDetectionStrategy.Eager,
  imports: [MatButtonModule, TranslatePipe],
  template: `
    @if (auth.isEdition()) {
      <section class="mt-2 space-y-2" data-digikam-sync>
        <p class="m-0 text-xs text-[var(--mat-sys-on-surface-variant)]">{{ I18N.digikam.sync_readonly | translate }}</p>
        @if (catalogs().length === 0) {
          <p class="m-0 text-xs" data-digikam-sync-empty>{{ I18N.digikam.sync_empty | translate }}</p>
        } @else {
          @if (catalogs().length > 1) {
            <label class="block text-xs">{{ I18N.digikam.sync_pick | translate }}
              <select data-digikam-sync-catalog class="mt-1 min-h-11 w-full rounded border border-[var(--mat-sys-outline)] bg-[var(--mat-sys-surface)] px-2 text-sm"
                [value]="catalogId()" (change)="choose($any($event.target).value)">
                @for (catalog of catalogs(); track catalog.id) {
                  <option [value]="catalog.id">{{ catalog.label }}</option>
                }
              </select>
            </label>
          }
          <button type="button" mat-stroked-button data-digikam-sync-preview class="w-full"
            [disabled]="busy()" (click)="preview()">
            {{ I18N.digikam.sync_button | translate }}
          </button>
          @if (lastDate(); as date) {
            <p class="m-0 text-xs" data-digikam-sync-last>{{ I18N.digikam.sync_last | translate:{ date } }}</p>
          }
          @if (phase() === 'importing') {
            <p class="m-0 text-xs" role="status" data-digikam-sync-progress>{{ I18N.digikam.sync_progress | translate }}</p>
          }
          @if (plan(); as captured) {
            <div class="space-y-1 text-xs" data-digikam-sync-plan>
              <p class="m-0">{{ I18N.digikam.sync_added | translate:{ count: captured.would_add } }}</p>
              <p class="m-0">{{ I18N.digikam.sync_kept | translate:{ count: captured.would_keep } }}</p>
              <p class="m-0">{{ I18N.digikam.sync_excluded | translate:{ count: captured.excluded_assignments } }}</p>
              <div class="flex gap-2">
                <button type="button" data-digikam-sync-confirm class="min-h-11 px-2 text-xs underline"
                  [disabled]="busy()" (click)="confirm()">{{ I18N.digikam.sync_confirm | translate }}</button>
                <button type="button" data-digikam-sync-cancel class="min-h-11 px-2 text-xs underline"
                  [disabled]="busy()" (click)="plan.set(null)">{{ I18N.digikam.sync_cancel | translate }}</button>
              </div>
            </div>
          }
          @if (notice(); as text) {
            <p class="m-0 text-xs" role="status" data-digikam-sync-notice>{{ text }}</p>
          }
        }
      </section>
    }
  `,
})
export class DigikamSyncButtonComponent {
  protected readonly I18N = I18N;
  protected readonly auth = inject(AuthService);
  private readonly api = inject(ApiService);
  private readonly i18n = inject(I18nService);
  private readonly destroyed = signal(false);

  readonly catalogs = signal<SyncCatalog[]>([]);
  readonly catalogId = signal('');
  readonly plan = signal<SyncPreview | null>(null);
  readonly phase = signal<'idle' | 'preview' | 'importing' | 'done' | 'error'>('idle');
  readonly noticeKey = signal('');
  readonly noticeParams = signal<Record<string, string | number>>({});
  readonly receipt = signal<SyncReceipt | null>(null);

  readonly busy = computed(() => this.phase() === 'importing' || this.phase() === 'preview');
  readonly notice = computed(() => {
    const key = this.noticeKey();
    return key ? this.i18n.t(key, this.noticeParams()) : '';
  });
  readonly lastDate = computed(() => formatStamp(this.receipt()?.last_success_at));

  constructor() {
    inject(DestroyRef).onDestroy(() => this.destroyed.set(true));
    effect(() => {
      if (this.auth.isEdition()) void this.load();
    });
  }

  choose(id: string): void {
    this.catalogId.set(id);
    this.plan.set(null);
    this.noticeKey.set('');
    const row = this.receipts.find(item => item.catalog_id === id) ?? null;
    this.receipt.set(row);
  }

  private receipts: SyncReceipt[] = [];

  async preview(): Promise<void> {
    if (this.busy() || !this.catalogId()) return;
    this.noticeKey.set('');
    this.phase.set('preview');
    try {
      const plan = await firstValueFrom(this.api.post<SyncPreview>('/digikam/sync/preview', { catalog_id: this.catalogId() }));
      if (this.destroyed()) return;
      this.plan.set(plan);
      this.phase.set('idle');
    } catch (error) {
      this.fail(error);
    }
  }

  async confirm(): Promise<void> {
    const captured = this.plan();
    if (!captured || this.busy()) return;
    this.phase.set('importing');
    try {
      const started = await firstValueFrom(this.api.post<{ job_id: string }>('/digikam/sync/apply', { catalog_id: captured.catalog_id }));
      const job = await this.wait(started.job_id);
      if (this.destroyed()) return;
      if (job.phase === 'error') {
        this.noticeKey.set(I18N.digikam.sync_error);
        this.phase.set('error');
        return;
      }
      this.plan.set(null);
      this.noticeKey.set(I18N.digikam.sync_done);
      this.noticeParams.set({ added: job.added ?? 0, kept: job.kept ?? 0 });
      this.phase.set('done');
      await this.load();
    } catch (error) {
      this.fail(error);
    }
  }

  private async load(): Promise<void> {
    try {
      const [catalogs, status] = await Promise.all([
        firstValueFrom(this.api.get<{ catalogs: SyncCatalog[] }>('/digikam/sync/catalogs')),
        firstValueFrom(this.api.get<{ receipts: SyncReceipt[] }>('/digikam/sync/status')),
      ]);
      if (this.destroyed()) return;
      this.catalogs.set(catalogs.catalogs);
      this.receipts = status.receipts;
      const current = this.catalogId();
      const id = catalogs.catalogs.some(row => row.id === current) ? current : (catalogs.catalogs[0]?.id ?? '');
      this.catalogId.set(id);
      this.receipt.set(status.receipts.find(row => row.catalog_id === id) ?? null);
    } catch {
      if (!this.destroyed()) this.catalogs.set([]);
    }
  }

  private async wait(jobId: string): Promise<SyncJob> {
    const deadline = Date.now() + 5 * 60 * 1000;
    while (Date.now() < deadline) {
      const job = await firstValueFrom(this.api.get<SyncJob>(`/digikam/sync/jobs/${jobId}`));
      if (job.phase !== 'importing' || this.destroyed()) return job;
      await new Promise(resolve => setTimeout(resolve, 250));
    }
    return { job_id: jobId, phase: 'error', error: 'timeout' };
  }

  private fail(error: unknown): void {
    if (this.destroyed()) return;
    const response = error as { status?: number; error?: { detail?: string } };
    const detail = response.error?.detail;
    this.noticeKey.set(
      response.status === 409 ? I18N.digikam.sync_busy
        : detail === 'writer_active' ? I18N.digikam.sync_open
          : I18N.digikam.sync_error,
    );
    this.noticeParams.set({});
    this.phase.set('error');
  }
}

function formatStamp(value: string | null | undefined): string {
  if (!value) return '';
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return '';
  const pad = (part: number) => String(part).padStart(2, '0');
  return `${pad(date.getDate())}/${pad(date.getMonth() + 1)}/${date.getFullYear()} ${pad(date.getHours())}:${pad(date.getMinutes())}`;
}
