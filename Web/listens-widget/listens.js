// Recent ListenBrainz listens for any element with class "lb-widget".
// Data: /1/user/<user>/listens?count=10 and /1/user/<user>/playing-now.
// A fresh result is reused for 60 s (sessionStorage) when the page loads or
// comes back into view. If ListenBrainz can't be reached, the last good
// listens are shown from localStorage. The widget refreshes every 60 s while
// the tab is visible, always from ListenBrainz.
(() => {
  'use strict';

  const API = 'https://api.listenbrainz.org/1/user/';
  const CACHE_MS = 60 * 1000;
  const REFRESH_MS = 60 * 1000;
  const DEFAULT_USER = 'urazaliev';

  function readStore(storage, key) {
    try {
      const raw = storage.getItem(key);
      return raw ? JSON.parse(raw) : null;
    } catch {
      return null;
    }
  }

  function writeStore(storage, key, value) {
    try {
      storage.setItem(key, JSON.stringify(value));
    } catch {
      // Storage full or blocked: the widget still works, just without a cache.
    }
  }

  async function fetchJSON(url) {
    const response = await fetch(url, { headers: { Accept: 'application/json' } });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    return response.json();
  }

  // `useCache` is off for the 60 s timer: the cached result is stamped when
  // its fetch finished, so at the next tick it's a little under 60 s old and
  // would be reused, leaving "Playing now" a minute behind.
  async function load(user, useCache) {
    const key = `lb-widget:${user}`;
    const fresh = useCache ? readStore(sessionStorage, key) : null;
    if (fresh && Date.now() - fresh.at < CACHE_MS) return { ...fresh, offline: false };

    const base = API + encodeURIComponent(user);
    // Each request on its own: a failed /playing-now shouldn't throw away
    // good listens.
    const [listens, playing] = await Promise.allSettled([
      fetchJSON(`${base}/listens?count=10`),
      fetchJSON(`${base}/playing-now`),
    ]);
    if (listens.status === 'fulfilled') {
      const entry = {
        at: Date.now(),
        listens: listens.value?.payload?.listens ?? [],
        playing: playing.status === 'fulfilled' ? playing.value?.payload?.listens?.[0] ?? null : null,
      };
      writeStore(sessionStorage, key, entry);
      writeStore(localStorage, key, entry);
      return { ...entry, offline: false };
    }
    // Saved listens are history: whatever was playing then isn't now.
    const saved = readStore(localStorage, key);
    if (saved) return { ...saved, playing: null, offline: true };
    throw listens.reason;
  }

  // Cover art comes from the Cover Art Archive when the listen is mapped to
  // a MusicBrainz release.
  function releaseMBID(listen) {
    const metadata = listen?.track_metadata ?? {};
    return metadata.mbid_mapping?.caa_release_mbid
      ?? metadata.mbid_mapping?.release_mbid
      ?? metadata.additional_info?.release_mbid
      ?? null;
  }

  const relative = new Intl.RelativeTimeFormat(undefined, { numeric: 'auto' });

  function timeAgo(unixSeconds) {
    const seconds = Math.round(unixSeconds - Date.now() / 1000);
    const units = [['day', 86400], ['hour', 3600], ['minute', 60]];
    for (const [unit, size] of units) {
      if (Math.abs(seconds) >= size) return relative.format(Math.round(seconds / size), unit);
    }
    return relative.format(0, 'minute');
  }

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = text;
    return node;
  }

  function artwork(listen) {
    const mbid = releaseMBID(listen);
    const placeholder = el('div', 'lb-widget__art lb-widget__art--empty');
    placeholder.setAttribute('aria-hidden', 'true');
    if (!mbid) return placeholder;

    const img = el('img', 'lb-widget__art');
    img.src = `https://coverartarchive.org/release/${encodeURIComponent(mbid)}/front-250`;
    img.alt = '';
    img.loading = 'lazy';
    img.decoding = 'async';
    img.addEventListener('error', () => img.replaceWith(placeholder), { once: true });
    return img;
  }

  function item(listen, nowPlaying) {
    const metadata = listen.track_metadata ?? {};
    const li = el('li', nowPlaying ? 'lb-widget__item lb-widget__item--now' : 'lb-widget__item');
    li.append(artwork(listen));

    const text = el('div', 'lb-widget__text');
    text.append(
      el('div', 'lb-widget__track', metadata.track_name ?? 'Unknown track'),
      el('div', 'lb-widget__artist', metadata.artist_name ?? 'Unknown artist'),
    );
    li.append(text);

    if (nowPlaying) {
      li.append(el('span', 'lb-widget__time lb-widget__time--now', 'Playing now'));
    } else {
      li.append(el('time', 'lb-widget__time', timeAgo(listen.listened_at)));
    }
    return li;
  }

  function widgetHeader(user) {
    const header = el('div', 'lb-widget__header');
    header.append(el('h2', 'lb-widget__title', 'Recently played'));
    const link = el('a', 'lb-widget__user', user);
    link.href = `https://listenbrainz.org/user/${encodeURIComponent(user)}/`;
    link.rel = 'noopener';
    header.append(link);
    return header;
  }

  // Blank rows in the place of the ten listens, so the page around the
  // widget doesn't move when they arrive.
  function renderLoading(root, user) {
    const list = el('ul', 'lb-widget__list lb-widget__list--loading');
    list.setAttribute('aria-hidden', 'true');
    for (let row = 0; row < 10; row += 1) {
      const li = el('li', 'lb-widget__item');
      const text = el('div', 'lb-widget__text');
      text.append(el('div', 'lb-widget__track', '\u00a0'), el('div', 'lb-widget__artist', '\u00a0'));
      li.append(el('div', 'lb-widget__art'), text);
      list.append(li);
    }
    root.replaceChildren(widgetHeader(user), list);
  }

  function render(root, user, data) {
    const list = el('ul', 'lb-widget__list');
    if (data.playing) list.append(item(data.playing, true));
    for (const listen of data.listens) list.append(item(listen, false));

    const children = [widgetHeader(user)];
    if (list.children.length) {
      children.push(list);
    } else {
      children.push(el('p', 'lb-widget__status', 'No listens yet.'));
    }
    if (data.offline) {
      children.push(el('p', 'lb-widget__note', `ListenBrainz is unreachable. Showing listens saved ${savedWhen(data.at)}.`));
    }
    root.replaceChildren(...children);
  }

  // "at 3:12 PM" today, "on Dec 6, 3:12 PM" on another day.
  function savedWhen(at) {
    const saved = new Date(at);
    const time = { hour: 'numeric', minute: '2-digit' };
    if (saved.toDateString() === new Date().toDateString()) {
      return `at ${saved.toLocaleTimeString([], time)}`;
    }
    const sameYear = saved.getFullYear() === new Date().getFullYear();
    const date = { month: 'short', day: 'numeric', ...(sameYear ? {} : { year: 'numeric' }) };
    return `on ${saved.toLocaleString([], { ...date, ...time })}`;
  }

  function mount(root) {
    const user = root.dataset.user || DEFAULT_USER;
    let busy = false;

    async function refresh(useCache) {
      if (busy) return;
      busy = true;
      try {
        render(root, user, await load(user, useCache));
      } catch {
        root.replaceChildren(el('p', 'lb-widget__status', 'Couldn’t load listens right now.'));
      } finally {
        busy = false;
      }
    }

    renderLoading(root, user);
    refresh(true);
    setInterval(() => {
      if (document.visibilityState === 'visible') refresh(false);
    }, REFRESH_MS);
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState === 'visible') refresh(true);
    });
  }

  document.querySelectorAll('.lb-widget').forEach(mount);
})();
