const REPO = 'Omar-Hedaya/VeSec';
const RELEASE_API = `https://api.github.com/repos/${REPO}/releases/latest`;
const FALLBACK_URL = `https://github.com/${REPO}/releases/latest`;

function initMobileMenu() {
  const toggle = document.querySelector('.menu-toggle');
  const nav = document.getElementById('primary-nav');
  if (!toggle || !nav) return;

  toggle.addEventListener('click', () => {
    const isOpen = nav.classList.toggle('open');
    toggle.setAttribute('aria-expanded', String(isOpen));
  });

  nav.querySelectorAll('a').forEach((link) => {
    link.addEventListener('click', () => {
      nav.classList.remove('open');
      toggle.setAttribute('aria-expanded', 'false');
    });
  });
}

function pickAndroidAsset(assets, version) {
  if (!Array.isArray(assets)) return null;
  const lower = (a) => (typeof a?.name === 'string' ? a.name.toLowerCase() : '');
  const apks = assets.filter((a) => {
    const name = lower(a);
    return name.endsWith('.apk') && !name.includes('rolling');
  });
  const verToken = typeof version === 'string' && version ? `v${version.toLowerCase()}` : null;
  if (verToken) {
    const matched = apks.filter((a) => lower(a).includes(verToken));
    if (matched.length > 0) {
      return matched.find((a) => lower(a).includes('arm64')) || matched[0];
    }
  }
  return apks.find((a) => lower(a).includes('arm64')) || apks[0] || null;
}

function pickWindowsAsset(assets, version) {
  if (!Array.isArray(assets)) return null;
  const lower = (a) => (typeof a?.name === 'string' ? a.name.toLowerCase() : '');
  const candidates = assets.filter((a) => {
    const name = lower(a);
    return !name.includes('rolling') && (name.endsWith('.exe') || (name.endsWith('.zip') && name.includes('windows')));
  });
  const pickBest = (list) =>
    list.find((a) => lower(a).endsWith('.exe') && lower(a).includes('setup')) ||
    list.find((a) => lower(a).endsWith('.exe')) ||
    list.find((a) => lower(a).endsWith('.zip') && lower(a).includes('windows')) ||
    null;
  const verToken = typeof version === 'string' && version ? `v${version.toLowerCase()}` : null;
  if (verToken) {
    const matched = candidates.filter((a) => lower(a).includes(verToken));
    if (matched.length > 0) {
      return pickBest(matched);
    }
  }
  return pickBest(candidates);
}

function setHref(id, url) {
  const el = document.getElementById(id);
  if (el && url) {
    el.href = url;
  }
}

function extractCleanVersion(release) {
  const candidates = [release?.name, release?.tag_name];
  for (const raw of candidates) {
    if (typeof raw !== 'string') continue;
    const match = raw.match(/v?(\d+\.\d+\.\d+)/i);
    if (match) return match[1];
  }
  return null;
}

function setButtonText(id, text) {
  const el = document.getElementById(id);
  if (!el) return;
  const span = el.querySelector('span');
  if (span) {
    span.textContent = text;
  } else {
    el.textContent = text;
  }
}

function formatSizeMB(bytes) {
  if (typeof bytes !== 'number' || !Number.isFinite(bytes) || bytes <= 0) return null;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function summarizeReleaseNotes(body) {
  if (typeof body !== 'string') return '';
  const cleaned = body
    .replace(/^#+\s*/gm, '')
    .trim();
  if (!cleaned) return '';
  const lines = cleaned.split(/\r?\n/).slice(0, 6).join('\n');
  return lines.length > 360 ? `${lines.slice(0, 357)}...` : lines;
}

function initCopyCommand() {
  const btn = document.getElementById('copy-firewall-btn');
  const code = document.getElementById('firewall-cmd');
  if (!btn || !code) return;

  btn.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(code.textContent.trim());
      btn.textContent = 'تم النسخ';
    } catch (_) {
      btn.textContent = 'تعذر النسخ';
    }
    window.setTimeout(() => {
      btn.textContent = 'نسخ';
    }, 2000);
  });
}

function initShareSite() {
  const btn = document.getElementById('share-site-btn');
  if (!btn) return;

  btn.addEventListener('click', async () => {
    const shareUrl = 'https://omar-hedaya.github.io/VeSec/';
    if (navigator.share) {
      try {
        await navigator.share({
          title: 'VeSec — شارك ملفاتك وتواصل بدون إنترنت',
          text: 'تطبيق مجاني ومفتوح المصدر لنقل الملفات والدردشة عبر الشبكة المحلية بتشفير HTTPS/TLS.',
          url: shareUrl,
        });
        return;
      } catch (_) {
        // User cancelled or share failed; fall back to clipboard only if unsupported.
        return;
      }
    }
    try {
      await navigator.clipboard.writeText(shareUrl);
      const original = btn.textContent;
      btn.textContent = 'تم نسخ الرابط';
      window.setTimeout(() => {
        btn.textContent = original;
      }, 2000);
    } catch (_) {
      // Ignore clipboard errors gracefully.
    }
  });
}

async function loadLatestRelease() {
  const versionLabel = document.getElementById('version-label');
  const releaseNotesLink = document.getElementById('release-notes-link');
  const downloadMeta = document.getElementById('download-meta');
  const downloadSizes = document.getElementById('download-sizes');
  const notesCard = document.getElementById('release-notes-preview');
  const notesSnippet = document.getElementById('release-notes-snippet');
  const notesMoreLink = document.getElementById('release-notes-more');

  try {
    const res = await fetch(RELEASE_API, {
      cache: 'no-store',
      headers: { Accept: 'application/vnd.github+json' },
    });
    if (!res.ok) {
      throw new Error(`HTTP ${res.status}`);
    }

    const release = await res.json();
    const version = extractCleanVersion(release);
    const displayVersion = version ? `VeSec v${version}` : 'VeSec';
    const releasePage = release.html_url || FALLBACK_URL;

    if (versionLabel) {
      versionLabel.textContent = displayVersion;
    }
    if (releaseNotesLink) {
      releaseNotesLink.href = releasePage;
    }
    if (notesMoreLink) {
      notesMoreLink.href = releasePage;
    }
    setHref('trust-release-link', releasePage);

    let manifest = null;
    const manifestAsset = Array.isArray(release.assets)
      ? release.assets.find((a) => typeof a?.name === 'string' && (a.name === 'version.json' || a.name === 'release-manifest.json'))
      : null;
    if (manifestAsset?.browser_download_url) {
      try {
        const mRes = await fetch(manifestAsset.browser_download_url, { cache: 'no-store' });
        if (mRes.ok) {
          manifest = await mRes.json();
        }
      } catch (_) {}
    }

    const findAssetByName = (name) =>
      typeof name === 'string' && name.trim() && Array.isArray(release.assets)
        ? release.assets.find((a) => a?.name === name.trim()) || null
        : null;

    const manifestAndroidName = manifest?.android_asset || manifest?.assets?.androidArm64;
    const manifestWinSetupName = manifest?.windows_setup_asset || manifest?.assets?.windowsInstaller;
    const manifestWinZipName = manifest?.windows_zip_asset || manifest?.assets?.windowsX64;

    const androidAsset = findAssetByName(manifestAndroidName) || pickAndroidAsset(release.assets, version);
    const windowsAsset =
      findAssetByName(manifestWinSetupName) || findAssetByName(manifestWinZipName) || pickWindowsAsset(release.assets, version);

    setHref('hero-android-btn', androidAsset?.browser_download_url || releasePage);
    setHref('dl-android-btn', androidAsset?.browser_download_url || releasePage);
    setHref('hero-windows-btn', windowsAsset?.browser_download_url || releasePage);
    setHref('dl-windows-btn', windowsAsset?.browser_download_url || releasePage);

    const androidText = `تحميل ${displayVersion} (Android)`;
    const windowsText = `تحميل ${displayVersion} (Windows)`;
    setButtonText('hero-android-btn', androidText);
    setButtonText('dl-android-label', androidText);
    setButtonText('hero-windows-btn', windowsText);
    setButtonText('dl-windows-label', windowsText);

    if (downloadMeta) {
      downloadMeta.textContent = displayVersion;
    }

    if (downloadSizes) {
      const sizeParts = [];
      const androidSize = formatSizeMB(androidAsset?.size);
      const windowsSize = formatSizeMB(windowsAsset?.size);
      if (androidSize) sizeParts.push(`Android: ${androidSize}`);
      if (windowsSize) sizeParts.push(`Windows: ${windowsSize}`);
      downloadSizes.textContent = sizeParts.join(' • ');
      downloadSizes.hidden = sizeParts.length === 0;
    }

    if (notesCard && notesSnippet) {
      const snippet = summarizeReleaseNotes(release.body);
      if (snippet) {
        notesSnippet.textContent = snippet;
        notesCard.hidden = false;
      }
    }
  } catch (_) {
    if (versionLabel) {
      versionLabel.textContent = 'VeSec';
    }
    if (downloadMeta) {
      downloadMeta.textContent = 'تعذر الاتصال بخدمة GitHub حاليًا.';
    }
    const fallbackLink = document.getElementById('download-fallback-link');
    if (fallbackLink) {
      fallbackLink.hidden = false;
    }
    setHref('hero-android-btn', FALLBACK_URL);
    setHref('dl-android-btn', FALLBACK_URL);
    setHref('hero-windows-btn', FALLBACK_URL);
    setHref('dl-windows-btn', FALLBACK_URL);
    setHref('release-notes-link', FALLBACK_URL);
    setHref('trust-release-link', FALLBACK_URL);
  }
}

function initInlineCopyButtons() {
  document.querySelectorAll('[data-copy-text]').forEach((btn) => {
    btn.addEventListener('click', async () => {
      const text = btn.dataset.copyText || '';
      if (!text) return;
      const original = btn.textContent;
      try {
        await navigator.clipboard.writeText(text);
        btn.textContent = 'تم النسخ';
      } catch (_) {
        btn.textContent = 'تعذر النسخ';
      }
      window.setTimeout(() => {
        btn.textContent = original;
      }, 1800);
    });
  });
}

function initChangelogModal() {
  const openBtn = document.getElementById('open-changelog-btn');
  const closeBtn = document.getElementById('close-changelog-btn');
  const modal = document.getElementById('changelog-modal');
  const content = document.getElementById('changelog-content');
  if (!openBtn || !closeBtn || !modal || !content) return;

  let loaded = false;
  const openModal = async () => {
    if (typeof modal.showModal === 'function') {
      modal.showModal();
    } else {
      window.open('https://github.com/Omar-Hedaya/VeSec/blob/main/CHANGELOG.md', '_blank', 'noopener,noreferrer');
      return;
    }
    if (loaded) return;
    try {
      const res = await fetch('https://raw.githubusercontent.com/Omar-Hedaya/VeSec/main/CHANGELOG.md', { cache: 'no-store' });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      content.textContent = await res.text();
      loaded = true;
    } catch (_) {
      content.textContent = 'تعذر تحميل سجل التغييرات الآن. يمكنك عرضه مباشرة عبر الرابط أدناه على GitHub.';
    }
  };

  openBtn.addEventListener('click', () => {
    void openModal();
  });
  closeBtn.addEventListener('click', () => modal.close());
  modal.addEventListener('click', (e) => {
    if (e.target === modal) modal.close();
  });
}

function initKeyboardShortcuts() {
  document.addEventListener('keydown', (e) => {
    if (e.ctrlKey || e.metaKey || e.altKey) return;
    const tag = (e.target?.tagName || '').toLowerCase();
    if (tag === 'input' || tag === 'textarea' || tag === 'select' || e.target?.isContentEditable) return;

    if (e.key === 'd' || e.key === 'D') {
      const el = document.getElementById('download');
      if (el) el.scrollIntoView({ behavior: 'smooth' });
    } else if (e.key === '/') {
      const faq = document.getElementById('faq');
      if (!faq) return;
      e.preventDefault();
      faq.scrollIntoView({ behavior: 'smooth' });
      const firstSummary = faq.querySelector('details > summary');
      if (firstSummary) {
        firstSummary.focus({ preventScroll: true });
      }
    }
  });
}

function initSmartOsHighlight() {
  const ua = (navigator.userAgent || '').toLowerCase();
  const isWindows = ua.includes('windows');
  const isAndroid = ua.includes('android');
  if (!isWindows || isAndroid) return;

  const swap = (primaryId, secondaryId) => {
    const primary = document.getElementById(primaryId);
    const secondary = document.getElementById(secondaryId);
    if (!primary || !secondary) return;
    primary.classList.remove('btn-secondary');
    primary.classList.add('btn-primary');
    secondary.classList.remove('btn-primary');
    secondary.classList.add('btn-secondary');
  };

  swap('hero-windows-btn', 'hero-android-btn');
  swap('dl-windows-btn', 'dl-android-btn');
}

function initQuickStartTabs() {
  const tabs = Array.from(document.querySelectorAll('.qs-tab'));
  const panels = Array.from(document.querySelectorAll('.qs-panel'));
  if (!tabs.length || !panels.length) return;

  tabs.forEach((tab) => {
    tab.addEventListener('click', () => {
      const targetId = tab.getAttribute('aria-controls');
      tabs.forEach((t) => {
        const active = t === tab;
        t.classList.toggle('is-active', active);
        t.setAttribute('aria-selected', String(active));
      });
      panels.forEach((p) => {
        p.hidden = p.id !== targetId;
      });
    });
  });
}

function initSpeedEstimator() {
  const sizeContainer = document.getElementById('size-pills');
  const netContainer = document.getElementById('net-pills');
  const output = document.getElementById('estimator-output');
  if (!sizeContainer || !netContainer || !output) return;

  let sizeMB = 1024;
  let speedMBs = 45;

  const render = () => {
    const seconds = Math.max(1, Math.round(sizeMB / speedMBs));
    if (seconds < 60) {
      output.textContent = `~${seconds} ثانية`;
    } else {
      const mins = Math.floor(seconds / 60);
      const rem = seconds % 60;
      output.textContent = rem > 0 ? `~${mins} د ${rem} ث` : `~${mins} دقيقة`;
    }
  };

  sizeContainer.addEventListener('click', (e) => {
    const btn = e.target.closest('button[data-size-mb]');
    if (!btn) return;
    sizeMB = Number(btn.dataset.sizeMb) || 1024;
    sizeContainer.querySelectorAll('.est-pill').forEach((p) => p.classList.toggle('is-active', p === btn));
    render();
  });

  netContainer.addEventListener('click', (e) => {
    const btn = e.target.closest('button[data-speed-mbs]');
    if (!btn) return;
    speedMBs = Number(btn.dataset.speedMbs) || 45;
    netContainer.querySelectorAll('.est-pill').forEach((p) => p.classList.toggle('is-active', p === btn));
    render();
  });

  render();
}

const FEATURES_JSON_URL = 'features.json?v=2';

function renderWhatsNewChangelog(entries) {
  const list = document.getElementById('whats-new-list');
  const badge = document.getElementById('whats-new-count-badge');
  if (!list) return;

  if (!Array.isArray(entries) || entries.length === 0) {
    const empty = document.createElement('p');
    empty.className = 'features-loading';
    empty.textContent = 'لا توجد تحديثات مسجّلة حاليًا.';
    list.replaceChildren(empty);
    return;
  }

  const fragment = document.createDocumentFragment();
  entries.forEach((entry) => {
    const article = document.createElement('article');
    article.className = 'changelog-entry';

    const head = document.createElement('div');
    head.className = 'changelog-entry-head';

    const titleWrap = document.createElement('div');
    titleWrap.className = 'changelog-entry-title-wrap';

    if (typeof entry?.tag === 'string' && entry.tag.trim()) {
      const tag = document.createElement('span');
      tag.className = 'changelog-tag';
      tag.textContent = entry.tag.trim();
      titleWrap.appendChild(tag);
    }

    const title = document.createElement('strong');
    title.textContent = typeof entry?.title === 'string' ? entry.title : '';
    titleWrap.appendChild(title);

    head.appendChild(titleWrap);

    if (typeof entry?.date === 'string' && entry.date.trim()) {
      const date = document.createElement('span');
      date.className = 'changelog-date';
      date.textContent = entry.date.trim();
      head.appendChild(date);
    }

    article.appendChild(head);

    const items = Array.isArray(entry?.items) ? entry.items : [];
    if (items.length > 0) {
      const ul = document.createElement('ul');
      ul.className = 'changelog-items';
      items.forEach((text) => {
        if (typeof text !== 'string' || !text.trim()) return;
        const li = document.createElement('li');
        li.textContent = text.trim();
        ul.appendChild(li);
      });
      article.appendChild(ul);
    }

    fragment.appendChild(article);
  });

  list.replaceChildren(fragment);
  if (badge) {
    badge.textContent = `${entries.length} تحديثات`;
  }
}

function initFullFeaturesAccordion() {
  const container = document.getElementById('features-categories');
  const countBadge = document.getElementById('features-count-badge');
  const toggleAllBtn = document.getElementById('toggle-all-features-btn');
  if (!container) return;

  const syncToggleAll = () => {
    if (!toggleAllBtn) return;
    const items = Array.from(container.querySelectorAll(':scope > details'));
    if (items.length === 0) {
      toggleAllBtn.setAttribute('aria-expanded', 'false');
      return;
    }
    const allOpen = items.every((d) => d.open);
    toggleAllBtn.setAttribute('aria-expanded', String(allOpen));
  };

  if (toggleAllBtn) {
    toggleAllBtn.addEventListener('click', () => {
      const expand = toggleAllBtn.getAttribute('aria-expanded') !== 'true';
      container.querySelectorAll(':scope > details').forEach((d) => {
        d.open = expand;
      });
      syncToggleAll();
    });
  }

  container.addEventListener(
    'toggle',
    (e) => {
      if (e.target && e.target.matches('details.feature-cat-item')) {
        syncToggleAll();
      }
    },
    { capture: true },
  );

  const renderCategories = (categories) => {
    const fragment = document.createDocumentFragment();
    let totalItems = 0;

    categories.forEach((cat) => {
      const items = Array.isArray(cat?.items) ? cat.items : [];
      totalItems += items.length;

      const details = document.createElement('details');
      details.className = 'feature-cat-item';

      const summary = document.createElement('summary');
      summary.className = 'feature-cat-summary';

      const titleWrap = document.createElement('span');
      titleWrap.className = 'feature-cat-title-wrap';

      const title = document.createElement('span');
      title.className = 'feature-cat-title';
      title.textContent = typeof cat?.title === 'string' ? cat.title : '';
      titleWrap.appendChild(title);

      if (typeof cat?.summary === 'string' && cat.summary.trim()) {
        const sub = document.createElement('span');
        sub.className = 'feature-cat-sub';
        sub.textContent = cat.summary;
        titleWrap.appendChild(sub);
      }

      const count = document.createElement('span');
      count.className = 'feature-cat-count';
      count.textContent = `${items.length}`;
      count.setAttribute('aria-label', `${items.length} ميزة`);

      summary.appendChild(titleWrap);
      summary.appendChild(count);
      details.appendChild(summary);

      const body = document.createElement('div');
      body.className = 'feature-cat-body';

      const list = document.createElement('ul');
      list.className = 'feature-cat-list';

      items.forEach((item) => {
        const li = document.createElement('li');
        li.className = 'feature-item-card';

        const head = document.createElement('div');
        head.className = 'feature-item-head';

        const name = document.createElement('strong');
        name.textContent = typeof item?.title === 'string' ? item.title : '';
        head.appendChild(name);

        if (Array.isArray(item?.platforms) && item.platforms.length > 0) {
          const platforms = document.createElement('span');
          platforms.className = 'feature-platforms';
          item.platforms.forEach((plat) => {
            if (typeof plat !== 'string' || !plat.trim()) return;
            const chip = document.createElement('span');
            chip.className = 'platform-chip';
            chip.textContent = plat.trim();
            platforms.appendChild(chip);
          });
          head.appendChild(platforms);
        }

        li.appendChild(head);

        if (typeof item?.description === 'string' && item.description.trim()) {
          const desc = document.createElement('p');
          desc.textContent = item.description;
          li.appendChild(desc);
        }

        list.appendChild(li);
      });

      body.appendChild(list);
      details.appendChild(body);
      fragment.appendChild(details);
    });

    container.replaceChildren(fragment);
    if (countBadge) {
      countBadge.textContent = `${categories.length} أقسام • ${totalItems} ميزة`;
    }
    syncToggleAll();
  };

  fetch(FEATURES_JSON_URL, { cache: 'no-store' })
    .then((res) => {
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      return res.json();
    })
    .then((data) => {
      const categories = Array.isArray(data?.categories) ? data.categories : [];
      if (categories.length === 0) throw new Error('Empty features list');
      renderCategories(categories);
      renderWhatsNewChangelog(data?.changelog);
    })
    .catch(() => {
      const fallback = document.createElement('p');
      fallback.className = 'features-loading';
      fallback.textContent = 'تعذر تحميل قائمة المميزات حاليًا. حاول تحديث الصفحة.';
      container.replaceChildren(fallback);
      renderWhatsNewChangelog([]);
    });
}

document.addEventListener('DOMContentLoaded', () => {
  const yearEl = document.getElementById('year');
  if (yearEl) {
    yearEl.textContent = String(new Date().getFullYear());
  }
  initMobileMenu();
  initSmartOsHighlight();
  initQuickStartTabs();
  initSpeedEstimator();
  initFullFeaturesAccordion();
  initCopyCommand();
  initInlineCopyButtons();
  initChangelogModal();
  initKeyboardShortcuts();
  initShareSite();
  void loadLatestRelease();
});
