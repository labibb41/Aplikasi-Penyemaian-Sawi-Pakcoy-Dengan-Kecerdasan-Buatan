const { INCUBATOR_ID, getFirebaseApp, sendFcmAndLog } = require('../lib/firebase');

function calculateDayIndex(tglMulai) {
  if (!tglMulai) return null;
  const start = typeof tglMulai.toDate === 'function' ? tglMulai.toDate() : new Date(tglMulai);
  if (Number.isNaN(start.getTime())) return null;

  // Hitung selisih hari berdasarkan tanggal kalender WIB (UTC+7).
  const wibOffsetMs = 7 * 60 * 60 * 1000;
  const nowWib = new Date(Date.now() + wibOffsetMs);
  const startWib = new Date(start.getTime() + wibOffsetMs);

  const todayUtc = Date.UTC(nowWib.getUTCFullYear(), nowWib.getUTCMonth(), nowWib.getUTCDate());
  const startUtc = Date.UTC(startWib.getUTCFullYear(), startWib.getUTCMonth(), startWib.getUTCDate());
  const diffDays = Math.floor((todayUtc - startUtc) / (24 * 60 * 60 * 1000)) + 1;
  return Math.max(1, diffDays);
}

module.exports = async (req, res) => {
  if (req.method !== 'GET' && req.method !== 'POST') {
    return res.status(405).json({ error: 'Method Not Allowed' });
  }

  try {
    getFirebaseApp();
    const db = require('firebase-admin').firestore();
    const incRef = db.collection('incubators').doc(INCUBATOR_ID);
    const incSnap = await incRef.get();
    const incData = incSnap.data() || {};

    const lastSeenMs = Number(incData.lastSeenAtMs || 0);
    const seenRecently = lastSeenMs > 0 && Date.now() - lastSeenMs <= 10 * 60 * 1000;
    const isOnline = incData.isOnline === true && (lastSeenMs === 0 || seenRecently);
    const espText = isOnline ? 'Terhubung' : 'Tidak Terhubung';
    const activePlantId = incData.activePlantId;

    let plantSummary = 'Belum ada tanaman aktif yang dipilih.';
    if (activePlantId) {
      const plantSnap = await incRef.collection('plants').doc(String(activePlantId)).get();
      if (plantSnap.exists) {
        const plant = plantSnap.data() || {};
        const name = plant.name || `Tanaman #${activePlantId}`;
        const day = calculateDayIndex(plant.tglMulai);
        const dayText = day ? ` (Hari ke-${day})` : '';
        plantSummary = `Tanaman "${name}"${dayText} sedang aktif.`;
      }
    }

    const title = 'Laporan Pagi SemaiKu';
    const body = `${plantSummary} Status ESP32: ${espText}.`;

    await sendFcmAndLog(db, 'daily_summary', title, body);

    return res.status(200).json({ ok: true, title, body });
  } catch (err) {
    console.error('[Daily Summary Error]', err);
    return res.status(500).json({ error: err.message });
  }
};
