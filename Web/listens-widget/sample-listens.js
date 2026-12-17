// Made-up listens for sample.html. It answers the widget's two ListenBrainz
// requests (listens and playing-now) from the data below, in ListenBrainz's
// response shape, so the page works offline and fetches nothing. The
// artists and tracks are invented, and no listen has a MusicBrainz release,
// so the widget shows its placeholder instead of album art.
(() => {
  'use strict';

  const playingNow = { artist: 'Juniper Avenue', track: 'Night Ferry', album: 'Tidal Postcards' };
  // Minutes before the page was opened.
  const listens = [
    { minutesAgo: 6, artist: 'Harbor Moths', track: 'Foghorn', album: 'Undertow Hymns' },
    { minutesAgo: 11, artist: 'Mira Solano', track: 'Honey in the Engine', album: 'Glass Orchard' },
    { minutesAgo: 15, artist: 'The Copper Kites', track: 'Static Bloom', album: 'Weather Balloon' },
    { minutesAgo: 19, artist: 'Rue Meridian', track: 'Last Tram Home', album: 'Postcards from Nowhere' },
    { minutesAgo: 24, artist: 'The Lantern Society', track: 'Ghost Coast', album: 'Midnight Atlas' },
    { minutesAgo: 75, artist: 'Kiko Marlowe', track: 'Window Seat', album: 'Sunroom Tapes' },
    { minutesAgo: 79, artist: 'Oslo Garden Club', track: 'Snowmelt', album: 'Evergreen Static' },
    { minutesAgo: 190, artist: 'Delphine Okoro', track: 'Pixel Rain', album: 'Arcade Sunset' },
    { minutesAgo: 196, artist: 'Velvet Tramline', track: 'City of Bridges', album: 'Second Stop' },
    { minutesAgo: 1500, artist: 'Ada and the Lighthouse', track: 'Moth Song', album: 'Small Hours' },
  ];

  const now = Math.floor(Date.now() / 1000);
  const listen = (entry, listenedAt) => ({
    listened_at: listenedAt,
    track_metadata: { artist_name: entry.artist, track_name: entry.track, release_name: entry.album },
  });
  const responses = {
    listens: { payload: { count: listens.length, listens: listens.map((entry) => listen(entry, now - entry.minutesAgo * 60)) } },
    'playing-now': { payload: { count: 1, playing_now: true, listens: [listen(playingNow)] } },
  };

  const realFetch = window.fetch.bind(window);
  window.fetch = (input, init) => {
    const url = new URL(typeof input === 'string' ? input : input.url, location.href);
    if (url.hostname === 'api.listenbrainz.org') {
      const answer = responses[url.pathname.split('/').pop()];
      if (answer) {
        return Promise.resolve(new Response(JSON.stringify(answer), {
          headers: { 'Content-Type': 'application/json' },
        }));
      }
      return Promise.resolve(new Response('{}', { status: 404 }));
    }
    return realFetch(input, init);
  };
})();
