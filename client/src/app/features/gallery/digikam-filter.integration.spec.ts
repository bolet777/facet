import { signal } from '@angular/core';
import { TestBed } from '@angular/core/testing';
import { ActivatedRoute, Router } from '@angular/router';
import { MatSnackBar } from '@angular/material/snack-bar';
import { NEVER, Subject, of } from 'rxjs';
import { ApiService } from '../../core/services/api.service';
import { AuthService } from '../../core/services/auth.service';
import { AlbumService } from '../../core/services/album.service';
import { I18nService } from '../../core/services/i18n.service';
import { AssistantChangesService } from '../../core/agent/assistant-changes.service';
import {
  DEFAULT_FILTERS,
  activeFilterUnits,
  buildApiParams,
  countActiveFilters,
} from './gallery-filters.util';
import { GalleryStore } from './gallery.store';

describe('DigiKam gallery filter flow (store → API params)', () => {
  let store: GalleryStore;
  let apiGet: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    localStorage.clear();
    apiGet = vi.fn((path: string) => {
      if (path === '/filter_options/digikam_catalogs') {
        return of({ catalogs: [{ id: 'cat-a', label: 'Catalog A' }] });
      }
      if (path === '/filter_options/digikam_tags') {
        return of({
          tags: [
            { path_key: 'architecture', display_path: 'Architecture', name: 'Architecture', parent_path_key: null },
            { path_key: 'places\x1farchitecture', display_path: 'Places|Architecture', name: 'Architecture', parent_path_key: 'places' },
          ],
        });
      }
      return of({
        photos: [],
        total: 0,
        page: 1,
        per_page: 64,
        total_pages: 1,
        has_more: false,
      });
    });
    TestBed.configureTestingModule({
      providers: [
        GalleryStore,
        { provide: ApiService, useValue: { get: apiGet, post: vi.fn(() => of({})) } },
        { provide: Router, useValue: { url: '/', navigate: vi.fn(), events: new Subject(), currentNavigation: () => null } },
        { provide: ActivatedRoute, useValue: { snapshot: { queryParams: {} } } },
        { provide: AuthService, useValue: { status: signal({ user_id: 'alice', edition_authenticated: true }), identity: signal('0|'), isEdition: vi.fn(() => false) } },
        { provide: AlbumService, useValue: { list: vi.fn(() => of({ albums: [] })), update: vi.fn(() => of({})) } },
        { provide: MatSnackBar, useValue: { open: vi.fn(() => ({ onAction: () => NEVER, afterDismissed: () => NEVER })) } },
        { provide: I18nService, useValue: { t: (k: string) => k } },
        { provide: AssistantChangesService, useValue: { batch$: new Subject() } },
      ],
    });
    store = TestBed.inject(GalleryStore);
  });

  it('loads catalogs, tags, chips and builds the digiKam gallery query', async () => {
    await store.updateFilter('tag_provenance', 'digikam');
    expect(apiGet.mock.calls.some(([path]) => path === '/filter_options/digikam_catalogs')).toBe(true);
    expect(store.digikamCatalogs().length).toBe(1);

    apiGet.mockClear();
    await store.updateFilter('digikam_catalog', 'cat-a');
    expect(apiGet.mock.calls.some(
      ([path, params]) => path === '/filter_options/digikam_tags' && params?.['catalog_id'] === 'cat-a',
    )).toBe(true);
    expect(store.digikamTags().map(t => t.display_path)).toContain('Places|Architecture');

    await store.updateFilter('digikam_tag_path', 'architecture');
    const f = store.filters();
    expect(countActiveFilters(f)).toBeGreaterThanOrEqual(3);
    expect(activeFilterUnits(f)).toEqual(
      expect.arrayContaining(['tag_provenance', 'digikam_catalog', 'digikam_tag_path']),
    );
    const params = buildApiParams(f, false, 0.15);
    expect(params['tag_provenance']).toBe('digikam');
    expect(params['digikam_catalog']).toBe('cat-a');
    expect(params['digikam_tag_path']).toBe('architecture');
    expect(params['digikam_include_descendants']).toBeUndefined();

    await store.updateFilter('digikam_include_descendants', false);
    expect(buildApiParams(store.filters(), false, 0.15)['digikam_include_descendants']).toBe('0');
    expect(activeFilterUnits(store.filters())).toContain('digikam_include_descendants');
  });

  it('clears digiKam filters when leaving digiKam provenance and after reset', async () => {
    store.filters.set({
      ...DEFAULT_FILTERS,
      tag_provenance: 'digikam',
      digikam_catalog: 'cat-a',
      digikam_tag_path: 'architecture',
    });
    await store.updateFilter('tag_provenance', 'ai');
    expect(store.filters().digikam_catalog).toBe('');
    expect(store.filters().digikam_tag_path).toBe('');
    expect(activeFilterUnits(store.filters())).not.toContain('digikam_tag_path');

    store.filters.set({
      ...DEFAULT_FILTERS,
      tag_provenance: 'digikam',
      digikam_catalog: 'cat-a',
      digikam_tag_path: 'architecture',
    });
    apiGet.mockReturnValue(of({ photos: [], total: 0, page: 1, per_page: 64, total_pages: 1, has_more: false }));
    await store.resetFilters();
    expect(store.filters().tag_provenance).toBe('');
    expect(activeFilterUnits(store.filters())).not.toContain('digikam_catalog');
  });
});