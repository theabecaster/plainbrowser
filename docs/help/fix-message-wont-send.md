---
title: A message won't send
title_es: Un mensaje no se envía
keys: { en: [message won't send, messages won't send, can't send messages, message keeps failing, message not going, texts not sending, message never sends], es: [el mensaje no se envía, no puedo mandar mensajes, no salen mis mensajes, el mensaje sigue fallando, no se mandan los mensajes] }
context: { en: "Troubleshooting: a message in Messages that won't go, step by step.", es: "Solución de problemas: un mensaje en Messages que no sale, paso a paso." }
place: none
kind: fix
since: 2612091530
changed: {}
---
A message that won't go is most often waiting for a friend, a key change or the connection. A few checks tell which.

1. Does it say it sends when they accept? Your friend request isn't accepted yet; it goes the moment they accept [design: message-not-sent]. No: go to 2.
2. Does it say Not delivered, with Review? A key change is waiting: tap Review, then Accept [design: key-changed]. No: go to 3.
3. Does the line at the top of Messages say you're offline or cellular data is off for Plain? Turn it on in the iPhone's Settings app; messages go when you're back [likely]. It says Messages can't be reached: try again later [likely]. No line: go to 4.
4. Does Retry work? Tap the message, then Retry. Yes: it's sent. No: send it to the team [bug].
<!-- es -->
Un mensaje que no sale casi siempre está esperando a un amigo, un cambio de clave o la conexión. Unas comprobaciones dicen cuál.

1. ¿Dice que se envía cuando acepten? Tu solicitud de amistad aún no se aceptó; sale en cuanto la acepten [design: message-not-sent]. No: pasa al 2.
2. ¿Dice Not delivered, con Review? Hay un cambio de clave pendiente: toca Review y luego Accept [design: key-changed]. No: pasa al 3.
3. ¿La línea de arriba en Messages dice que estás sin conexión o que los datos móviles están apagados para Plain? Actívalos en la app Settings del iPhone; los mensajes salen al volver [likely]. Dice que no se puede conectar con Messages: inténtalo más tarde [likely]. Sin línea: pasa al 4.
4. ¿Funciona Retry? Toca el mensaje y luego Retry. Sí: ya se envió. No: mándaselo al equipo [bug].
