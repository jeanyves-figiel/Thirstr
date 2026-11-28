import { getLocales } from 'expo-localization';

// EN-23 OB-3 (#343): anonymous speed stats toggle (Settings › Privacy). en / fr / de.
const en = {
  title: 'Share anonymous speed stats',
  sub: 'How fast the app loads and sends, as counts only. Nothing about you, your chats or where you are. Never on mobile data with Data saver on.',
};
type S = typeof en;
const fr: S = {
  title: 'Partager des stats de vitesse anonymes',
  sub: "La vitesse de chargement et d'envoi, en simples comptes. Rien sur toi, tes chats ou ta position. Jamais en données mobiles avec l'économiseur activé.",
};
const de: S = {
  title: 'Anonyme Tempo-Statistiken teilen',
  sub: 'Wie schnell die App lädt und sendet, nur als Zahlen. Nichts über dich, deine Chats oder deinen Ort. Nie über mobile Daten, wenn der Datensparer an ist.',
};
const lang = getLocales()[0]?.languageCode ?? 'en';
export const pfx: S = lang === 'fr' ? fr : lang === 'de' ? de : en;
export { en as pfxEn, fr as pfxFr, de as pfxDe };
