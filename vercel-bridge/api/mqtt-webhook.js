const {
  admin,
  INCUBATOR_ID,
  getFirebaseApp,
  sendFcmAndLog,
} = require('../lib/firebase');

function parseBool(val) {
  if (val === null || val === undefined) return null;
  if (typeof val === 'boolean') return val;
  if (typeof val === 'number') return val !== 0;
  const s = String(val).trim().toLowerCase();
  if (s === 'true' || s === '1' || s === 'on') return true;
  if (s === 'false' || s === '0' || s === 'off') return false;
  return null;
}

function parsePayload(raw) {
  if (!raw) return {};
  if (typeof raw === 'object') return raw;
  try {
    return JSON.parse(String(raw));
  } catch {
    return { raw: String(raw) };
  }
}

function formatAlertNotification(payload) {
  if (payload.title && (payload.message || payload.body)) {
    return {
      title: String(payload.title),
      message: String(payload.message || payload.body),
    };
  }

  const type = String(payload.type || '').toLowerCase();
  const temp = payload.temperature != null ? `${payload.temperature}°C` : null;
  const hum = payload.humidity != null ? `${payload.humidity}%` : null;
  const soil =
    payload.soil_moisture != null ? `${payload.soil_moisture}%` : null;

  const sensorParts = [];
  if (temp) sensorParts.push(`Suhu: ${temp}`);
  if (hum) sensorParts.push(`Lembab: ${hum}`);
  if (soil) sensorParts.push(`Tanah: ${soil}`);
  const sensorInfo = sensorParts.length > 0 ? ` (${sensorParts.join(', ')})` : '';

  const templates = {
    fuzzy_fan_on: [
      'Fuzzy Logic: Kipas Menyala',
      `Kipas aktif mendinginkan inkubator.${sensorInfo}`,
    ],
    fuzzy_fan_off: [
      'Fuzzy Logic: Kipas Mati',
      `Kipas dimatikan karena suhu sudah normal.${sensorInfo}`,
    ],
    fuzzy_sprayer_on: [
      'Fuzzy Logic: Sprayer Menyala',
      `Penyiraman otomatis aktif.${sensorInfo}`,
    ],
    fuzzy_sprayer_off: [
      'Fuzzy Logic: Sprayer Mati',
      `Penyiraman otomatis selesai.${sensorInfo}`,
    ],
    schedule_sprayer_on: [
      'Jadwal: Sprayer Menyala',
      `Penyiraman terjadwal dimulai.${sensorInfo}`,
    ],
    schedule_sprayer_off: [
      'Jadwal: Sprayer Mati',
      `Penyiraman terjadwal selesai.${sensorInfo}`,
    ],
    lamp_on: ['Lampu Menyala', `Lampu grow light dinyalakan.${sensorInfo}`],
    lamp_off: ['Lampu Mati', `Lampu grow light dimatikan.${sensorInfo}`],
    lamp1_on: ['Lampu 1 Menyala', `Lampu utama (Lampu 1) dinyalakan.${sensorInfo}`],
    lamp1_off: ['Lampu 1 Mati', `Lampu utama (Lampu 1) dimatikan.${sensorInfo}`],
    lamp2_on: ['Lampu 2 Menyala', `Lampu booster (Lampu 2) dinyalakan.${sensorInfo}`],
    lamp2_off: ['Lampu 2 Mati', `Lampu booster (Lampu 2) dimatikan.${sensorInfo}`],
    sprayer_on: ['Sprayer Menyala', `Sprayer penyiraman dinyalakan.${sensorInfo}`],
    sprayer_off: ['Sprayer Mati', `Sprayer penyiraman dimatikan.${sensorInfo}`],
    fan_on: ['Kipas Menyala', `Kipas inkubator dinyalakan.${sensorInfo}`],
    fan_off: ['Kipas Mati', `Kipas inkubator dimatikan.${sensorInfo}`],
    temp_high: [
      'Peringatan: Suhu Tinggi',
      `Suhu inkubator melebihi batas optimal.${sensorInfo}`,
    ],
    temp_low: [
      'Peringatan: Suhu Rendah',
      `Suhu inkubator di bawah batas optimal.${sensorInfo}`,
    ],
  };

  if (templates[type]) {
    return {
      title: templates[type][0],
      message: templates[type][1],
      tag: resolveAlertTag(type),
    };
  }

  if (payload.message || payload.body) {
    return {
      title: 'Peringatan Inkubator',
      message: String(payload.message || payload.body),
      tag: resolveAlertTag(type || 'general'),
    };
  }

  if (type) {
    return {
      title: `Info Inkubator (${type.replace(/_/g, ' ')})`,
      message: sensorInfo ? sensorInfo.trim().slice(1, -1) : 'Status inkubator diperbarui.',
      tag: resolveAlertTag(type),
    };
  }

  return {
    title: 'Peringatan Inkubator',
    message: String(payload.raw || 'Ada pembaruan dari inkubator.'),
    tag: 'general',
  };
}

function resolveAlertTag(type) {
  if (type.includes('fan')) return 'fan';
  if (type.includes('sprayer')) return 'sprayer';
  if (type.includes('lamp1')) return 'lamp1';
  if (type.includes('lamp2')) return 'lamp2';
  if (type.includes('lamp')) return 'lamp';
  if (type.includes('temp')) return 'temp_alert';
  return type || 'general';
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') {
    return res.status(405).json({ error: 'Method Not Allowed' });
  }

  const expectedSecret = process.env.WEBHOOK_SECRET;
  if (expectedSecret) {
    const provided = req.headers['x-webhook-secret'];
    if (provided !== expectedSecret) {
      return res.status(401).json({ error: 'Unauthorized' });
    }
  }

  try {
    getFirebaseApp();
    const db = admin.firestore();
    const body = parsePayload(req.body);

    const topic = String(body.topic || '');
    const payload =
      body.payload !== undefined ? parsePayload(body.payload) : body;

    if (topic.endsWith('/alert')) {
      const { title, message, tag } = formatAlertNotification(payload);
      const alertTypeKey = String(payload.type || tag || 'alert').toLowerCase();

      // Cooldown 2 menit untuk alert berulang (misal temp_high) agar tidak spam.
      const docRef = db.collection('incubators').doc(INCUBATOR_ID);
      const snap = await docRef.get();
      const lastAlertMs = snap.data()?.lastAlertAt?.[alertTypeKey] || 0;
      const nowMs = Date.now();
      if (nowMs - lastAlertMs < 2 * 60 * 1000) {
        return res.status(200).json({ ok: true, skipped: 'alert_cooldown' });
      }

      await docRef.set(
        { lastAlertAt: { [alertTypeKey]: nowMs } },
        { merge: true }
      );
      await sendFcmAndLog(db, 'mqtt_alert', title, message, tag);
      return res.status(200).json({ ok: true, handled: 'alert' });
    }

    if (topic.endsWith('/status')) {
      const statusText = String(payload.raw || payload.status || '');
      if (statusText) {
        const docRef = db.collection('incubators').doc(INCUBATOR_ID);
        const snap = await docRef.get();
        const prevStatus = snap.data()?.lastStatus;
        if (prevStatus && prevStatus !== statusText) {
          await sendFcmAndLog(
            db,
            'device_status',
            'Status Perangkat',
            `Perangkat ${INCUBATOR_ID} sekarang ${statusText}.`
          );
        }
        await docRef.set(
          {
            lastStatus: statusText,
            isOnline: statusText.toLowerCase() === 'online',
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
      }
      return res.status(200).json({ ok: true, handled: 'status' });
    }

    if (topic.endsWith('/command')) {
      return res.status(200).json({ ok: true, skipped: 'command' });
    }

    // Default: perlakukan sebagai telemetry dan cek perubahan relay.
    const relayMap =
      payload.relay && typeof payload.relay === 'object' ? payload.relay : payload;

    const currentRelays = {
      fan: parseBool(relayMap.fan),
      sprayer: parseBool(relayMap.sprayer),
      lamp: parseBool(relayMap.lamp),
      lamp1: parseBool(relayMap.lamp1),
      lamp2: parseBool(relayMap.lamp2),
    };

    const docRef = db.collection('incubators').doc(INCUBATOR_ID);
    const snap = await docRef.get();
    const docData = snap.data() || {};
    const prevRelays = docData.lastRelays || {};
    const nowMs = Date.now();
    const lastSeenMs = docData.lastSeenAtMs || 0;
    const shouldRefreshOnline =
      docData.isOnline !== true || nowMs - lastSeenMs > 5 * 60 * 1000;
    const modePrefix =
      String(payload.mode || '').toLowerCase() === 'manual'
        ? 'Manual'
        : 'Fuzzy Logic';

    const labels = {
      fan: ['Kipas', 'kipas'],
      sprayer: ['Sprayer', 'sprayer'],
      lamp: ['Lampu', 'lampu'],
      lamp1: ['Lampu 1', 'lampu 1'],
      lamp2: ['Lampu 2', 'lampu 2'],
    };

    const updates = {};
    let relaysChanged = false;
    for (const [key, [cap, low]] of Object.entries(labels)) {
      const val = currentRelays[key];
      if (val === null) continue;
      updates[key] = val;

      const prev = prevRelays[key];
      if (prev === undefined || prev === null) {
        relaysChanged = true;
      } else if (prev !== val) {
        relaysChanged = true;
        const statusTxt = val ? 'Menyala' : 'Mati';
        await sendFcmAndLog(
          db,
          'actuator_change',
          `${modePrefix}: ${cap} ${statusTxt}`,
          `Status ${low} pada ${INCUBATOR_ID} berubah menjadi ${statusTxt.toLowerCase()}.`,
          key
        );
      }
    }

    const docUpdate = {};
    if (relaysChanged && Object.keys(updates).length > 0) {
      docUpdate.lastRelays = updates;
    }
    if (shouldRefreshOnline) {
      docUpdate.isOnline = true;
      docUpdate.lastSeenAtMs = nowMs;
      docUpdate.updatedAt = admin.firestore.FieldValue.serverTimestamp();
    }
    if (Object.keys(docUpdate).length > 0) {
      await docRef.set(docUpdate, { merge: true });
    }

    return res.status(200).json({ ok: true, handled: 'telemetry' });
  } catch (err) {
    console.error('[Webhook Error]', err);
    return res.status(500).json({ error: err.message });
  }
};
