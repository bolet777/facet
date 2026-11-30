import { computed, signal } from '@angular/core';
import { ComponentFixture, TestBed } from '@angular/core/testing';
import { provideHttpClient, withXhr } from '@angular/common/http';
import { HttpTestingController, provideHttpClientTesting } from '@angular/common/http/testing';
import { ApiService } from '../../core/services/api.service';
import { AuthService } from '../../core/services/auth.service';
import { I18nService } from '../../core/services/i18n.service';
import { DigikamSyncButtonComponent } from './digikam-sync-button.component';

describe('DigikamSyncButtonComponent', () => {
  let fixture: ComponentFixture<DigikamSyncButtonComponent>;
  let http: HttpTestingController;

  function build(edition = true): void {
    TestBed.resetTestingModule();
    TestBed.configureTestingModule({
      imports: [DigikamSyncButtonComponent],
      providers: [
        provideHttpClient(withXhr()),
        provideHttpClientTesting(),
        ApiService,
        { provide: AuthService, useValue: { isEdition: computed(() => edition) } },
        {
          provide: I18nService,
          useValue: {
            translations: signal({}),
            t: (key: string, vars?: Record<string, string | number>) =>
              vars ? `${key} ${JSON.stringify(vars)}` : key,
          },
        },
      ],
    });
    http = TestBed.inject(HttpTestingController);
    fixture = TestBed.createComponent(DigikamSyncButtonComponent);
    fixture.detectChanges();
  }

  function flushLoad(): void {
    http.expectOne('/api/digikam/sync/catalogs').flush({
      catalogs: [{ id: 'temp-cat', label: 'Temporary' }],
    });
    http.expectOne('/api/digikam/sync/status').flush({
      receipts: [{
        catalog_id: 'temp-cat', last_success_at: '2026-11-30T19:36:41+00:00',
        added: 1, kept: 0,
      }],
    });
  }

  afterEach(() => {
    fixture?.destroy();
    http?.verify();
    TestBed.resetTestingModule();
  });

  it('previews, confirms, and keeps the last success date', async () => {
    build();
    flushLoad();
    await fixture.whenStable();
    fixture.detectChanges();
    const root = fixture.nativeElement as HTMLElement;
    expect(root.querySelector('[data-digikam-sync-preview]')?.textContent).toContain('digikam.sync_button');
    expect(root.querySelector('[data-digikam-sync-last]')?.textContent).toContain('30/11/2026');

    root.querySelector<HTMLButtonElement>('[data-digikam-sync-preview]')!.click();
    const preview = http.expectOne('/api/digikam/sync/preview');
    expect(preview.request.body).toEqual({ catalog_id: 'temp-cat' });
    preview.flush({
      catalog_id: 'temp-cat', would_add: 2, would_keep: 1, would_remove: 0,
      photos: 2, definitions: 2, excluded_assignments: 4,
    });
    await fixture.whenStable();
    fixture.detectChanges();
    expect(root.querySelector('[data-digikam-sync-plan]')?.textContent).toContain('2');

    root.querySelector<HTMLButtonElement>('[data-digikam-sync-confirm]')!.click();
    http.expectOne('/api/digikam/sync/apply').flush({ job_id: 'abc', phase: 'importing' });
    await Promise.resolve();
    http.expectOne('/api/digikam/sync/jobs/abc').flush({
      job_id: 'abc', phase: 'done', added: 2, kept: 1,
    });
    await Promise.resolve();
    await Promise.resolve();
    flushLoad();
    await fixture.whenStable();
    fixture.detectChanges();
    expect(root.querySelector('[data-digikam-sync-notice]')?.textContent).toContain('digikam.sync_done');
    expect(root.querySelector('[data-digikam-sync-plan]')).toBeNull();
    expect(root.querySelector('[data-digikam-sync-last]')?.textContent).toContain('30/11/2026');
  });

  it('hides the control outside an edition session', () => {
    build(false);
    expect(fixture.nativeElement.querySelector('[data-digikam-sync]')).toBeNull();
    http.expectNone(() => true);
  });
});
