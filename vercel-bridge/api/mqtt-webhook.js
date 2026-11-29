const admin = require('firebase-admin');

const INCUBATOR_ID = 'inkubator_1';

function getFirebaseApp() {
  if (admin.apps.length > 0) {
    return admin.app();
  }
  const raw = process.env.FIREBASE_SERVICE_ACCOUNT;
  if (!raw) {
    throw new Error('Environment variable FIREBASE_SERVICE_ACCOUNT belum diatur.');
  }
  const serviceAccount = JSON.parse(raw);
  return admin.initializeApp({
    credential: admin.credential.cert(serviceAccount),
  });
}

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
  };

  if (templates[type]) {
    return { title: templates[type][0], message: templates[type][1] };
  }

  if (payload.message || payload.body) {
    return {
      title: 'Peringatan Inkubator',
      message: String(payload.message || payload.body),
    };
  }

  if (type) {
    return {
      title: `Info Inkubator (${type.replace(/_/g, ' ')})`,
      message: sensorInfo ? sensorInfo.trim().slice(1, -1) : 'Status inkubator diperbarui.',
    };
  }

  return {
    title: 'Peringatan Inkubator',
    message: String(payload.raw || 'Ada pembaruan dari inkubator.'),
  };
}

async function sendFcmAndLog(db, alertType, title, body) {
  const msg = {
    notification: { title, body },
    data: { type: alertType, title, body },
    topic: INCUBATOR_ID,
    android: { priority: 'high' },
  };

  await admin.messaging().send(msg);

  await db
    .collection('incubators')
    .doc(INCUBATOR_ID)
    .collection('alerts')
    .add({
      type: alertType,
      title,
      body,
      isRead: false,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });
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
      const { title, message } = formatAlertNotification(payload);
      await sendFcmAndLog(db, 'mqtt_alert', title, message);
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

    // Default: perlakukan sebagai telemetry dan cek perubahan relay.
    const relayMap =
      payload.relay && typeof payload.relay === 'object' ? payload.relay : payload;

    const currentRelays = {
      fan: parseBool(relayMap.fan),
      sprayer: parseBool(relayMap.sprayer),
      lamp1: parseBool(relayMap.lamp1),
      lamp2: parseBool(relayMap.lamp2),
    };

    const docRef = db.collection('incubators').doc(INCUBATOR_ID);
    const snap = await docRef.get();
    const prevRelays = snap.data()?.lastRelays || {};

    const labels = {
      fan: ['Kipas', 'kipas'],
      sprayer: ['Sprayer', 'sprayer'],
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
          `${cap} ${statusTxt}`,
          `Status ${low} pada ${INCUBATOR_ID} berubah menjadi ${statusTxt.toLowerCase()}.`
        );
      }
    }

    if (relaysChanged && Object.keys(updates).length > 0) {
      await docRef.set({ lastRelays: updates }, { merge: true });
    }

    return res.status(200).json({ ok: true, handled: 'telemetry' });
  } catch (err) {
    console.error('[Webhook Error]', err);
    return res.status(500).json({ error: err.message });
  }
};
