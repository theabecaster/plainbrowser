---
title: Tabs or favorites aren't on my other device
title_es: Mis pestañas o favoritos no están en mi otro dispositivo
keys: { en: [sync not working, not syncing, icloud not syncing, tabs not on my ipad, favorites not syncing, reading list not syncing, other device doesn't show], es: [no se sincroniza, la sincronización no funciona, icloud no sincroniza, mis pestañas no están en el ipad, favoritos no se sincronizan] }
context: { en: "Troubleshooting: iCloud sync between your devices, step by step.", es: "Solución de problemas: la sincronización de iCloud entre tus dispositivos, paso a paso." }
place: none
kind: fix
since: 2612091530
changed: {}
---
Plain syncs through your own iCloud. A few checks find what's holding it.

1. Is iCloud on for Plain on both devices? Plain has no switch of its own: turn it on in each device's Settings app, under your name, then iCloud [design: Sync › iCloud sync]. Yes: go to 2.
2. Is it a private tab, or history older than a month? Those never sync [design: Sync › iCloud sync]. No: go to 3.
3. Did Plain say iCloud is full? Make room in iCloud, and it syncs again [likely]. No: go to 4.
4. Are both devices on the same Apple Account? No: sync works only within one account [likely]. Yes: send it to the team [bug].
<!-- es -->
Plain sincroniza a través de tu propio iCloud. Unas comprobaciones encuentran qué lo frena.

1. ¿iCloud está activado para Plain en los dos dispositivos? Plain no tiene un interruptor propio: actívalo en la app Settings de cada dispositivo, en tu nombre y luego iCloud [design: Sync › iCloud sync]. Sí: pasa al 2.
2. ¿Es una pestaña privada, o historial de hace más de un mes? Eso nunca se sincroniza [design: Sync › iCloud sync]. No: pasa al 3.
3. ¿Plain dijo que iCloud está lleno? Libera espacio en iCloud y vuelve a sincronizar [likely]. No: pasa al 4.
4. ¿Los dos dispositivos usan la misma Apple Account? No: la sincronización solo funciona dentro de una cuenta [likely]. Sí: mándaselo al equipo [bug].
