// SOCAMACHIN · service worker : affiche le rappel avec ses boutons et gère la réponse.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));

self.addEventListener('notificationclick', e => {
  e.notification.close();
  const answer = (e.action === 'power' || e.action === 'outage') ? e.action : '';
  e.waitUntil((async () => {
    const all = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const c of all) {
      if ('focus' in c) { await c.focus(); c.postMessage({ type: 'answer', answer }); return; }
    }
    await self.clients.openWindow('./' + (answer ? '?answer=' + answer : ''));
  })());
});

// Prêt pour les rappels envoyés par le serveur (étape suivante), même application fermée.
self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) {}
  e.waitUntil(self.registration.showNotification(d.title || 'SOCAMACHIN', {
    body: d.body || 'Y a-t-il du courant chez vous en ce moment ?',
    icon: 'icon-192.png', badge: 'icon-192.png', tag: 'socamachin-check', renotify: true, requireInteraction: true,
    actions: [{ action: 'power', title: '⚡ Courant' }, { action: 'outage', title: '✕ Coupure' }]
  }));
});
