# How messengers show a friend's key change (2026-12-06)

For Plain's in-chat "Ana's identity changed." row (decisions, "Messages: the Accept row"). Read
from official help pages on 2026-12-06; Signal's and Wire's pages refused automated reads (403),
so their lines are from the apps' known behavior, marked as such.

| App | Holds messages? | Where, and the words | Verify path |
|---|---|---|---|
| Signal ([support](https://support.signal.org/hc/en-us/articles/360007060632)) | No by default: a gray line in the chat, messages flow. Only a contact you marked **verified** blocks the next send with a "safety number changed" sheet (Send anyway / View). From the app, not the page (403) | In the transcript where it happened: "Your safety number with Ana has changed." Tap opens the number | Safety number screen: scan the QR or compare 60 digits, Mark as verified |
| WhatsApp ([notifications](https://faq.whatsapp.com/1524220618005378), [verify](https://faq.whatsapp.com/820124435853543)) | Never. The notice is opt-in (Settings > Account > Security notifications), off by default | In the chat: "your security code with that contact has changed", Learn more | Contact > Encryption: QR or 60-digit code, compared in person or sent another way |
| iMessage Contact Key Verification ([Apple](https://support.apple.com/en-us/118246), [verify](https://support.apple.com/en-us/118247)) | No. Advisory only: "you might want to stop messaging that contact until you can verify." Only for people who turned CKV on | An alert in the conversation; a checkmark by verified names | Conversation details > Verify Contact…, compare a code in person or on FaceTime, Mark as Verified |
| Wire (support site 403) | From the app: messages flow, but a **verified** conversation loses its shield and the next send asks first (Send anyway / Show device) | A system line: "Ana started using a new device." | Device fingerprint per device, compared by hand |
| Threema ([levels](https://threema.com/en/faq/levels_expl)) | An ID's key never changes; a new phone keeps the ID via backup, or is a new ID to add | Verification dots (red, orange, green) on the contact | Scan the contact's QR in person for green |
| Telegram secret chats ([E2E](https://core.telegram.org/api/end-to-end)) | Bound to one device: a new device is a new secret chat; the old one ends | — | Compare the key picture |

What follows for Plain:

- Everyone else keeps it **calm**: one quiet line where it happened, never a dialog in the way. The
  usual cause is a new phone. Plain's row copies that tone: a soft card, "Usually a new phone or a
  reinstall."
- Only Plain **holds** by default. Signal and Wire hold only for a contact the user verified;
  WhatsApp and iMessage never do. Holding is the safer default (nothing reaches a key nobody
  approved), and it is why the row must offer Accept right there, one tap, with Check Code beside it.
- Verify paths are all "compare a code": Plain's Check Code opens the scanner it already has, whose
  match accepts the key as verified.
