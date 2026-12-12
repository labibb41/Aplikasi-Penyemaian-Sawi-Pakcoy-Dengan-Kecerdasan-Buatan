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

async function sendFcmAndLog(db, alertType, title, body, tag) {
  const notifTag = tag || alertType;
  const msg = {
    notification: { title, body },
    data: { type: alertType, title, body, tag: notifTag },
    topic: INCUBATOR_ID,
    android: {
      priority: 'high',
      collapseKey: notifTag,
      notification: {
        channelId: 'semaiku_actuator_channel',
        tag: notifTag,
        sound: 'default',
      },
    },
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

module.exports = {
  admin,
  INCUBATOR_ID,
  getFirebaseApp,
  sendFcmAndLog,
};
