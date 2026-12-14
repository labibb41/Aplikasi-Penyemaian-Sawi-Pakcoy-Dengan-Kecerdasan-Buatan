#include <Arduino.h>
#include <Wire.h>
#include <WiFi.h>
#include <PubSubClient.h>
#include <ArduinoJson.h>
#include <Preferences.h>
#include <strings.h>
#include <time.h>
#include <sys/time.h>
#include <hd44780.h>
#include <hd44780ioClass/hd44780_I2Cexp.h>

#define MQTT_AREA      "greenhouse"
#define MQTT_DEVICE_ID "greenhouse_1"

#define WIFI_SSID "Buncop 3"
#define WIFI_PASS "Petrokimia@2024"

/* ================= KONFIGURASI BROKER MQTT ================= */
// Mode Broker:
// true  = DUAL CLIENT AKTIF (Kirim paralel ke Server Perusahaan & EMQX Cloud secara bersamaan)
// false = SINGLE CLIENT (Hanya kirim ke EMQX Cloud)
#define ENABLE_DUAL_MQTT true

// 1) Parameter EMQX Cloud (Mode Internet Publik)
#define CLOUD_MQTT_HOST "w001eaad.ala.asia-southeast1.emqxsl.com"
#define CLOUD_MQTT_PORT 8883
#define CLOUD_MQTT_USER "greenhouse"
#define CLOUD_MQTT_PASS "greenhouse123"
#define MQTT_TLS 1
#define PREFIX "rahseey"

// 2) Parameter Intranet Perusahaan (Mode Lokal Greenhouse)
#define LOCAL_MQTT_HOST "10.14.41.20"
#define LOCAL_MQTT_PORT 1773
#define LOCAL_MQTT_USER "greenhouse"
#define LOCAL_MQTT_PASS "greenhouse123"
#define LOCAL_PREFIX "buncop/" MQTT_AREA "/" MQTT_DEVICE_ID

#define ENABLE_NTP_BACKUP true
#define TZ_OFFSET_SEC (7 * 3600)
#define NTP_SERVER_1 "pool.ntp.org"
#define NTP_SERVER_2 "id.pool.ntp.org"
#define NTP_SERVER_3 "time.google.com"

#if MQTT_TLS
#include <WiFiClientSecure.h>
WiFiClientSecure cloudNet;
#else
WiFiClient cloudNet;
#endif

PubSubClient mqttCloud(cloudNet);
#if ENABLE_DUAL_MQTT
WiFiClient localNet;
PubSubClient mqttLocal(localNet);
#endif
Preferences prefs;

#define SOIL_RX 16
#define SOIL_TX 17
#define AIR_RX 4
#define AIR_TX 18
#define SDA_PIN 21
#define SCL_PIN 22
#define SENSOR_BAUD 9600
#define RESPONSE_TIMEOUT_MS 300
#define READ_INTERVAL_MS 250
#define RETRY_COUNT 3
#define SOIL_FAIL_LIMIT 5
#define AIR_FAIL_LIMIT 5
#define LCD_COLS 20
#define LCD_ROWS 4

#define SOIL_SLAVE_ID 0x01
#define SOIL_FUNC 0x03
#define SOIL_REG_START 0x0000
#define SOIL_REG_COUNT 0x0001

#define AIR_SLAVE_ID 0x01
#define AIR_FUNC 0x04
#define AIR_REG_START 0x0001
#define AIR_REG_COUNT 0x0002

#define PIN_HUMIDIFIER 26
#define PIN_IRRIGATION 27
#define PIN_COOLING 33
#define PIN_PUMP 25
#define RELAY_ACTIVE_LOW false

#define CONTROL_INTERVAL_MS 200
#define LCD_INTERVAL_MS 500
#define LCD_REFRESH_MS 30000
#define PUBLISH_INTERVAL_MS 5000
#define SERIAL_INTERVAL_MS 2000
#define WIFI_RETRY_MS 20000
#define DEBOUNCE_MS 5000UL
#define PUMP_LEAD_MS 1500UL
#define PUMP_LAG_MS 1500UL
#define MANUAL_MAX_MS 600000UL
#define HUM_JUMP_MAX 15.0f
#define HUM_STABLE_N 40
#define HUM_FALLBACK_MS 15000UL
#define FILTER_N 8
#define FILTER_MIN 4
#define PULSE_RING 20

enum {
  P_AIR_TEMP_MAX,
  P_AIR_TEMP_HYST,
  P_AIR_HUM_MIN,
  P_AIR_HUM_BAND,
  P_AIR_HUM_LOCK,
  P_SOIL_MIN,
  P_SOIL_BAND,
  P_PULSE_MIN,
  P_PULSE_MAX,
  P_PULSE_GAIN,
  P_SOAK_S,
  P_MAX_PULSES_H,
  P_MAX_IRR_DAY,
  P_MIN_ON,
  P_MIN_OFF,
  P_FB_ON,
  P_FB_OFF,
  P_TIMER_ON,
  P_TIMER_INTERVAL,
  P_TIMER_DURATION,
  P_TIMER_START,
  P_TIMER_END,
  P_TIMER_SMART,
  P_COUNT
};

#define P_PRESET_COUNT P_TIMER_ON

struct ParamDef {
  const char *key;
  float lo;
  float hi;
  float pakcoy;
  float tomat;
};

const ParamDef paramDefs[P_COUNT] = {
  {"air_temp_max", 15.0f, 45.0f, 28.0f, 27.5f},
  {"air_temp_hyst", 0.5f, 6.0f, 2.0f, 1.5f},
  {"air_hum_min", 20.0f, 95.0f, 80.0f, 60.0f},
  {"air_hum_band", 2.0f, 30.0f, 5.0f, 10.0f},
  {"air_hum_lock", 60.0f, 100.0f, 90.0f, 85.0f},
  {"soil_hum_min", 0.0f, 100.0f, 40.0f, 30.0f},
  {"soil_band", 2.0f, 50.0f, 10.0f, 8.0f},
  {"pulse_min_s", 1.0f, 120.0f, 5.0f, 5.0f},
  {"pulse_max_s", 5.0f, 300.0f, 30.0f, 30.0f},
  {"pulse_gain", 0.1f, 10.0f, 1.5f, 1.5f},
  {"soak_s", 30.0f, 3600.0f, 180.0f, 180.0f},
  {"max_pulses_h", 1.0f, 20.0f, 6.0f, 6.0f},
  {"max_irr_day_s", 30.0f, 7200.0f, 900.0f, 900.0f},
  {"min_on_s", 5.0f, 600.0f, 20.0f, 20.0f},
  {"min_off_s", 5.0f, 3600.0f, 60.0f, 60.0f},
  {"fb_on_s", 10.0f, 600.0f, 60.0f, 60.0f},
  {"fb_off_s", 30.0f, 3600.0f, 300.0f, 300.0f},
  {"timer_on", 0.0f, 1.0f, 1.0f, 1.0f},
  {"timer_interval_h", 1.0f, 24.0f, 6.0f, 6.0f},
  {"timer_duration_s", 5.0f, 120.0f, 15.0f, 15.0f},
  {"timer_start_h", 0.0f, 23.0f, 6.0f, 6.0f},
  {"timer_end_h", 0.0f, 23.0f, 18.0f, 18.0f},
  {"timer_smart", 0.0f, 1.0f, 1.0f, 1.0f}
};

const char *profileNames[3] = {"PAKCOY", "TOMAT", "CUSTOM"};

float P[P_COUNT];
uint8_t profileId = 1;

hd44780_I2Cexp lcd;

float soilHumidity = 0;
float airTemperature = 0;
float airHumidity = 0;
bool soilValid = false;
bool airValid = false;
bool airHumValid = false;
bool lcdOk = false;
uint8_t soilFail = 0;
uint8_t airFail = 0;
unsigned long lastRead = 0;

const uint8_t relayPins[4] = {PIN_HUMIDIFIER, PIN_IRRIGATION, PIN_COOLING, PIN_PUMP};
const char *relayNames[4] = {"humidifier", "irrigation", "cooling", "pump"};
bool relayState[4] = {false, false, false, false};
unsigned long manualOnAt[4] = {0, 0, 0, 0};

bool autoMode = true;
bool publishNow = false;

struct Filter {
  float v[FILTER_N];
  uint8_t n;
  uint8_t head;
};

Filter fTemp;
Filter fHum;
Filter fSoil;

bool humTrusted = false;
uint16_t humStable = 0;
float humPrev = NAN;

bool tOk = false;
bool hOk = false;
bool sOk = false;
float tAvg = NAN;
float hAvg = NAN;
float sAvg = NAN;

bool mistOn = false;
bool mistLocked = false;
bool mistRestActive = false;
unsigned long mistChanged = 0;
unsigned long mistCondSince = 0;
unsigned long mistRestStart = 0;
unsigned long mistRestLen = 0;
unsigned long humUntrustedSince = 0;

enum IrrState { IRR_IDLE, IRR_PULSE, IRR_SOAK };
IrrState irrState = IRR_IDLE;
bool irrWant = false;
unsigned long irrStateAt = 0;
unsigned long irrPulseMs = 0;
unsigned long irrCondSince = 0;
unsigned long irrDayStart = 0;
unsigned long irrDayMs = 0;
unsigned long lastIrrOff = 0;
unsigned long pulseStarts[PULSE_RING];
bool pulseUsed[PULSE_RING];
uint8_t pulseHead = 0;

bool timerActive = false;
bool timerIrr = false;
bool timerMist = false;
unsigned long timerStartAt = 0;
long lastSlotKey = -1;

bool holdActive = false;
unsigned long holdStart = 0;
unsigned long leadStart = 0;

unsigned long lastControl = 0;
unsigned long lastLcd = 0;
unsigned long lastLcdFull = 0;
unsigned long lastPublish = 0;
unsigned long lastSerial = 0;
unsigned long lastWifiTry = 0;
unsigned long lastCloudMqttTry = 0;
unsigned long cloudMqttBackoff = 5000;
#if ENABLE_DUAL_MQTT
unsigned long lastLocalMqttTry = 0;
unsigned long localMqttBackoff = 5000;
#endif

char lcdCache[LCD_ROWS][LCD_COLS + 1];

float clampf(float x, float lo, float hi) {
  if (x < lo) {
    return lo;
  }
  if (x > hi) {
    return hi;
  }
  return x;
}

float r1(float x) {
  return roundf(x * 10.0f) / 10.0f;
}

unsigned long stampOf(unsigned long t) {
  return t ? t : 1;
}

uint16_t modbusCRC16(const uint8_t *buf, size_t len) {
  uint16_t crc = 0xFFFF;
  for (size_t i = 0; i < len; i++) {
    crc ^= buf[i];
    for (uint8_t b = 0; b < 8; b++) {
      if (crc & 0x0001) {
        crc = (crc >> 1) ^ 0xA001;
      } else {
        crc >>= 1;
      }
    }
  }
  return crc;
}

bool readModbusOnce(HardwareSerial &port, uint8_t slave, uint8_t func, uint16_t start, uint16_t count, uint16_t *out) {
  uint8_t req[8];
  req[0] = slave;
  req[1] = func;
  req[2] = (start >> 8) & 0xFF;
  req[3] = start & 0xFF;
  req[4] = (count >> 8) & 0xFF;
  req[5] = count & 0xFF;
  uint16_t crc = modbusCRC16(req, 6);
  req[6] = crc & 0xFF;
  req[7] = (crc >> 8) & 0xFF;

  while (port.available()) {
    port.read();
  }

  port.write(req, sizeof(req));
  port.flush();

  size_t respLen = 5 + count * 2;
  uint8_t buf[64];
  size_t idx = 0;
  unsigned long startTime = millis();

  while ((millis() - startTime) < RESPONSE_TIMEOUT_MS) {
    while (port.available() && idx < sizeof(buf)) {
      buf[idx++] = (uint8_t)port.read();
    }

    if (idx >= respLen) {
      for (size_t i = 0; i + respLen <= idx; i++) {
        if (buf[i] == slave && buf[i + 1] == func && buf[i + 2] == count * 2) {
          uint16_t crcCalc = modbusCRC16(&buf[i], respLen - 2);
          uint16_t crcRecv = buf[i + respLen - 2] | (buf[i + respLen - 1] << 8);
          if (crcCalc == crcRecv) {
            for (uint16_t k = 0; k < count; k++) {
              out[k] = ((uint16_t)buf[i + 3 + k * 2] << 8) | buf[i + 4 + k * 2];
            }
            return true;
          }
        }
      }
    }
  }

  return false;
}

bool readModbus(HardwareSerial &port, uint8_t slave, uint8_t func, uint16_t start, uint16_t count, uint16_t *out) {
  for (uint8_t i = 0; i < RETRY_COUNT; i++) {
    if (readModbusOnce(port, slave, func, start, count, out)) {
      return true;
    }
    delay(20);
  }
  return false;
}

void readSoil() {
  uint16_t regs[SOIL_REG_COUNT];
  bool ok = readModbus(Serial2, SOIL_SLAVE_ID, SOIL_FUNC, SOIL_REG_START, SOIL_REG_COUNT, regs);

  if (ok) {
    soilHumidity = regs[0] / 10.0;
    soilValid = true;
    soilFail = 0;
  } else {
    if (soilFail < 255) {
      soilFail++;
    }
    if (soilFail >= SOIL_FAIL_LIMIT) {
      soilValid = false;
    }
  }
}

void readAir() {
  uint16_t regs[AIR_REG_COUNT];
  bool ok = readModbus(Serial1, AIR_SLAVE_ID, AIR_FUNC, AIR_REG_START, AIR_REG_COUNT, regs);

  if (ok) {
    airTemperature = (int16_t)regs[0] / 10.0;
    airHumidity = regs[1] / 10.0;
    airValid = true;
    airHumValid = (airHumidity >= 0.0 && airHumidity <= 100.0);
    airFail = 0;
  } else {
    if (airFail < 255) {
      airFail++;
    }
    if (airFail >= AIR_FAIL_LIMIT) {
      airValid = false;
      airHumValid = false;
    }
  }
}

void filterReset(Filter &f) {
  f.n = 0;
  f.head = 0;
}

void filterAdd(Filter &f, float x) {
  f.v[f.head] = x;
  f.head = (f.head + 1) % FILTER_N;
  if (f.n < FILTER_N) {
    f.n++;
  }
}

bool filterReady(const Filter &f) {
  return f.n >= FILTER_MIN;
}

float filterAvg(const Filter &f) {
  if (f.n == 0) {
    return NAN;
  }
  float s = 0;
  for (uint8_t i = 0; i < f.n; i++) {
    s += f.v[i];
  }
  return s / f.n;
}

void updateHumTrust(bool fresh) {
  if (!airValid) {
    humTrusted = false;
    humStable = 0;
    humPrev = NAN;
    filterReset(fHum);
    return;
  }
  if (!fresh) {
    return;
  }
  if (!airHumValid) {
    humTrusted = false;
    humStable = 0;
    humPrev = NAN;
    filterReset(fHum);
    return;
  }
  float h = airHumidity;
  if (!isnan(humPrev) && fabsf(h - humPrev) > HUM_JUMP_MAX) {
    humTrusted = false;
    humStable = 0;
    filterReset(fHum);
  }
  humPrev = h;
  if (!humTrusted) {
    humStable++;
    if (humStable >= HUM_STABLE_N) {
      humTrusted = true;
    }
  }
  if (humTrusted) {
    filterAdd(fHum, h);
  }
}

void ingestSensors() {
  bool freshSoil = soilValid && soilFail == 0;
  bool freshAir = airValid && airFail == 0;

  if (!soilValid) {
    filterReset(fSoil);
  } else if (freshSoil) {
    if (soilHumidity >= 0.0f && soilHumidity <= 100.0f) {
      filterAdd(fSoil, soilHumidity);
    } else {
      filterReset(fSoil);
    }
  }

  if (!airValid) {
    filterReset(fTemp);
  } else if (freshAir) {
    if (airTemperature > -20.0f && airTemperature < 80.0f) {
      filterAdd(fTemp, airTemperature);
    } else {
      filterReset(fTemp);
    }
  }

  updateHumTrust(freshAir);
}

void computeInputs() {
  tOk = airValid && filterReady(fTemp);
  hOk = airValid && humTrusted && filterReady(fHum);
  sOk = soilValid && filterReady(fSoil);
  tAvg = tOk ? filterAvg(fTemp) : NAN;
  hAvg = hOk ? filterAvg(fHum) : NAN;
  sAvg = sOk ? filterAvg(fSoil) : NAN;
}

bool timeValid() {
  return time(nullptr) > 1700000000L;
}

bool localNow(struct tm &t) {
  time_t n = time(nullptr);
  if (n <= 1700000000L) {
    return false;
  }
  localtime_r(&n, &t);
  return true;
}

bool isIntParam(int i) {
  return i == P_MAX_PULSES_H || i >= P_TIMER_ON;
}

void saveParams() {
  char k[8];
  prefs.putUChar("prof", profileId);
  for (int i = 0; i < P_COUNT; i++) {
    snprintf(k, sizeof(k), "p%d", i);
    prefs.putFloat(k, P[i]);
  }
}

void loadParams() {
  char k[8];
  profileId = prefs.getUChar("prof", 1);
  if (profileId > 2) {
    profileId = 1;
  }
  for (int i = 0; i < P_COUNT; i++) {
    snprintf(k, sizeof(k), "p%d", i);
    float f = prefs.getFloat(k, paramDefs[i].tomat);
    if (isnan(f)) {
      f = paramDefs[i].tomat;
    }
    P[i] = clampf(f, paramDefs[i].lo, paramDefs[i].hi);
  }
  if (P[P_PULSE_MAX] < P[P_PULSE_MIN]) {
    P[P_PULSE_MAX] = P[P_PULSE_MIN];
  }
  if (P[P_TIMER_END] < P[P_TIMER_START]) {
    P[P_TIMER_END] = P[P_TIMER_START];
  }
}

void applyProfile(uint8_t id) {
  if (id < 2) {
    for (int i = 0; i < P_PRESET_COUNT; i++) {
      P[i] = id == 0 ? paramDefs[i].pakcoy : paramDefs[i].tomat;
    }
  }
  profileId = id;
  saveParams();
}

bool jsonNum(JsonVariantConst v, float &out) {
  if (v.is<bool>()) {
    out = v.as<bool>() ? 1.0f : 0.0f;
    return true;
  }
  if (v.is<float>()) {
    out = v.as<float>();
    return true;
  }
  return false;
}

bool applyParamsJson(const char *body) {
  JsonDocument doc;
  if (deserializeJson(doc, body)) {
    return false;
  }
  JsonObjectConst obj = doc.as<JsonObjectConst>();
  if (obj.isNull()) {
    return false;
  }
  bool changed = false;
  bool climate = false;
  for (int i = 0; i < P_COUNT; i++) {
    JsonVariantConst v = obj[paramDefs[i].key];
    float f;
    if (v.isNull() || !jsonNum(v, f)) {
      continue;
    }
    if (f < paramDefs[i].lo || f > paramDefs[i].hi) {
      continue;
    }
    if (isIntParam(i)) {
      f = roundf(f);
    }
    if (P[i] != f) {
      P[i] = f;
      changed = true;
      if (i < P_PRESET_COUNT) {
        climate = true;
      }
    }
  }
  if (P[P_PULSE_MAX] < P[P_PULSE_MIN]) {
    P[P_PULSE_MAX] = P[P_PULSE_MIN];
  }
  if (P[P_TIMER_END] < P[P_TIMER_START]) {
    P[P_TIMER_END] = P[P_TIMER_START];
  }
  if (climate) {
    profileId = 2;
  }
  if (changed) {
    saveParams();
  }
  return changed;
}

void setRelay(int i, bool on) {
  if (relayState[i] == on) {
    return;
  }
  if (i == 1 && !on) {
    lastIrrOff = millis();
  }
  relayState[i] = on;
  digitalWrite(relayPins[i], (on ^ RELAY_ACTIVE_LOW) ? HIGH : LOW);
  publishNow = true;
}

float soilTarget() {
  return fminf(100.0f, P[P_SOIL_MIN] + P[P_SOIL_BAND]);
}

int pulsesLastHour(unsigned long now) {
  int c = 0;
  for (int i = 0; i < PULSE_RING; i++) {
    if (pulseUsed[i] && (now - pulseStarts[i]) < 3600000UL) {
      c++;
    }
  }
  return c;
}

void recordPulse(unsigned long now) {
  pulseStarts[pulseHead] = now;
  pulseUsed[pulseHead] = true;
  pulseHead = (pulseHead + 1) % PULSE_RING;
}

void irrReset() {
  irrState = IRR_IDLE;
  irrWant = false;
  irrCondSince = 0;
}

void irrStartPulse(unsigned long now) {
  float secs = clampf(P[P_PULSE_GAIN] * (soilTarget() - sAvg), P[P_PULSE_MIN], P[P_PULSE_MAX]);
  irrPulseMs = (unsigned long)(secs * 1000.0f);
  irrWant = true;
  irrState = IRR_PULSE;
  irrStateAt = now;
  irrCondSince = 0;
  recordPulse(now);
}

void irrStep(unsigned long now) {
  float sMin = P[P_SOIL_MIN];
  float target = soilTarget();
  bool capDay = irrDayMs >= (unsigned long)(P[P_MAX_IRR_DAY] * 1000.0f);
  bool capHour = pulsesLastHour(now) >= (int)P[P_MAX_PULSES_H];

  switch (irrState) {
    case IRR_IDLE:
      irrWant = false;
      if (sOk && sAvg < sMin && !capDay && !capHour) {
        if (irrCondSince == 0) {
          irrCondSince = stampOf(now);
        }
        if ((now - irrCondSince) >= DEBOUNCE_MS) {
          irrStartPulse(now);
        }
      } else {
        irrCondSince = 0;
      }
      break;

    case IRR_PULSE:
      if (!sOk || capDay || (now - irrStateAt) >= irrPulseMs) {
        irrWant = false;
        if (!sOk) {
          irrState = IRR_IDLE;
          irrCondSince = 0;
        } else {
          irrState = IRR_SOAK;
          irrStateAt = now;
        }
      }
      break;

    case IRR_SOAK:
      irrWant = false;
      if ((now - irrStateAt) >= (unsigned long)(P[P_SOAK_S] * 1000.0f)) {
        if (sOk && sAvg < target && !capDay && !capHour) {
          irrStartPulse(now);
        } else {
          irrState = IRR_IDLE;
          irrCondSince = 0;
        }
      }
      break;
  }
}

void mistReset() {
  mistOn = false;
  mistLocked = false;
  mistRestActive = false;
  mistCondSince = 0;
  humUntrustedSince = 0;
  mistChanged = millis() - 3600000UL;
}

void mistStep(unsigned long now) {
  float tOn = P[P_AIR_TEMP_MAX];
  float tOff = tOn - P[P_AIR_TEMP_HYST];
  float hOn = P[P_AIR_HUM_MIN];
  float hOff = hOn + P[P_AIR_HUM_BAND];
  float lockHi = P[P_AIR_HUM_LOCK];
  unsigned long minOn = (unsigned long)(P[P_MIN_ON] * 1000.0f);
  unsigned long minOff = (unsigned long)(P[P_MIN_OFF] * 1000.0f);

  if (hOk) {
    humUntrustedSince = 0;
  } else if (humUntrustedSince == 0) {
    humUntrustedSince = stampOf(now);
  }
  bool fbReady = hOk || (humUntrustedSince != 0 && (now - humUntrustedSince) >= HUM_FALLBACK_MS);

  bool high = tOk && tAvg > tOn && fbReady;
  bool low = hOk && hAvg < hOn;
  bool clearT = !tOk || tAvg <= tOff;
  bool clearH = !hOk || hAvg >= hOff;

  if (hOk) {
    if (hAvg >= lockHi) {
      mistLocked = true;
    } else if (hAvg < lockHi - 3.0f) {
      mistLocked = false;
    }
  } else {
    mistLocked = false;
  }

  bool want = mistOn;

  if (mistLocked) {
    want = false;
  } else if (!mistOn) {
    bool resting = mistRestActive && (now - mistRestStart) < mistRestLen;
    if (!resting) {
      mistRestActive = false;
    }
    bool cond = high || low;
    if (cond) {
      if (mistCondSince == 0) {
        mistCondSince = stampOf(now);
      }
    } else {
      mistCondSince = 0;
    }
    if (cond && !resting && (now - mistCondSince) >= DEBOUNCE_MS && (now - mistChanged) >= minOff) {
      want = true;
    }
  } else {
    mistCondSince = 0;
    if (clearT && clearH && (now - mistChanged) >= minOn) {
      want = false;
    }
    if (!hOk && (now - mistChanged) >= (unsigned long)(P[P_FB_ON] * 1000.0f)) {
      want = false;
      mistRestActive = true;
      mistRestStart = now;
      mistRestLen = (unsigned long)(P[P_FB_OFF] * 1000.0f);
    }
  }

  if (want != mistOn) {
    mistOn = want;
    mistChanged = now;
    mistCondSince = 0;
  }
}

bool isSlotHour(int h) {
  int s = (int)P[P_TIMER_START];
  int e = (int)P[P_TIMER_END];
  int iv = (int)P[P_TIMER_INTERVAL];
  if (iv < 1) {
    iv = 1;
  }
  return h >= s && h <= e && ((h - s) % iv) == 0;
}

int nextSlotMinutes(const struct tm &t) {
  if (P[P_TIMER_ON] < 0.5f) {
    return -1;
  }
  int cm = t.tm_hour * 60 + t.tm_min;
  int best = -1;
  for (int d = 0; d < 2; d++) {
    for (int h = 0; h < 24; h++) {
      if (!isSlotHour(h)) {
        continue;
      }
      int sm = d * 1440 + h * 60;
      if (sm > cm) {
        int delta = sm - cm;
        if (best < 0 || delta < best) {
          best = delta;
        }
      }
    }
  }
  return best;
}

void timerRun(bool smart, unsigned long now) {
  bool inclIrr = true;
  bool inclMist = true;
  if (smart) {
    bool recent = (now - lastIrrOff) < (unsigned long)(P[P_SOAK_S] * 1000.0f);
    inclIrr = !relayState[1] && !recent && (!sOk || sAvg < soilTarget());
    inclMist = !relayState[2] && !mistOn && !(hOk && hAvg >= P[P_AIR_HUM_LOCK]);
  }
  if (!inclIrr && !inclMist) {
    return;
  }
  timerActive = true;
  timerIrr = inclIrr;
  timerMist = inclMist;
  timerStartAt = now;
  publishNow = true;
}

void timerCheck(unsigned long now) {
  if (P[P_TIMER_ON] < 0.5f) {
    return;
  }
  struct tm t;
  if (!localNow(t)) {
    return;
  }
  if (t.tm_min != 0 || !isSlotHour(t.tm_hour)) {
    return;
  }
  long key = ((long)t.tm_year * 366 + t.tm_yday) * 24 + t.tm_hour;
  if (key == lastSlotKey) {
    return;
  }
  lastSlotKey = key;
  timerRun(P[P_TIMER_SMART] > 0.5f, now);
}

void timerTick(unsigned long now) {
  if (timerActive && (now - timerStartAt) >= (unsigned long)(P[P_TIMER_DURATION] * 1000.0f)) {
    timerActive = false;
    timerIrr = false;
    timerMist = false;
    publishNow = true;
  }
}

void applyActuators(bool reqIrr, bool reqMist, unsigned long now) {
  setRelay(0, reqMist);
  bool reqWater = reqIrr || reqMist;

  if (reqWater) {
    holdActive = false;
    setRelay(1, reqIrr);
    setRelay(2, reqMist);
    if (!relayState[3]) {
      if (leadStart == 0) {
        leadStart = stampOf(now);
      }
      if ((now - leadStart) >= PUMP_LEAD_MS) {
        setRelay(3, true);
      }
    }
  } else {
    leadStart = 0;
    if (relayState[3]) {
      setRelay(3, false);
      holdActive = true;
      holdStart = now;
    }
    if (!(holdActive && (now - holdStart) < PUMP_LAG_MS)) {
      holdActive = false;
      setRelay(1, false);
      setRelay(2, false);
    }
  }
}

void allRelaysOff() {
  for (int i = 0; i < 4; i++) {
    setRelay(i, false);
  }
  holdActive = false;
  leadStart = 0;
}

void resetAuto() {
  irrReset();
  mistReset();
  timerActive = false;
  timerIrr = false;
  timerMist = false;
}

void setMode(bool wantAuto) {
  if (autoMode == wantAuto) {
    return;
  }
  autoMode = wantAuto;
  allRelaysOff();
  resetAuto();
  publishNow = true;
}

void controlTick(unsigned long now, unsigned long dt) {
  if (relayState[1]) {
    irrDayMs += dt;
  }
  if ((now - irrDayStart) >= 86400000UL) {
    irrDayStart = now;
    irrDayMs = 0;
  }

  computeInputs();

  if (autoMode) {
    irrStep(now);
    mistStep(now);
    timerCheck(now);
    timerTick(now);
    bool reqIrr = irrWant || (timerActive && timerIrr);
    bool reqMist = mistOn || (timerActive && timerMist);
    applyActuators(reqIrr, reqMist, now);
  } else {
    for (int i = 0; i < 4; i++) {
      if (relayState[i] && (now - manualOnAt[i]) >= MANUAL_MAX_MS) {
        setRelay(i, false);
      }
    }
  }
}

void printLine(uint8_t row, const char *text) {
  if (!lcdOk) {
    return;
  }
  char buf[LCD_COLS + 1];
  snprintf(buf, sizeof(buf), "%-*s", LCD_COLS, text);
  if (strcmp(buf, lcdCache[row]) == 0) {
    return;
  }
  strcpy(lcdCache[row], buf);
  lcd.setCursor(0, row);
  lcd.print(buf);
}

void lcdInvalidate() {
  for (uint8_t r = 0; r < LCD_ROWS; r++) {
    lcdCache[r][0] = '\x01';
    lcdCache[r][1] = 0;
  }
}

bool isMqttConnected() {
#if ENABLE_DUAL_MQTT
  return mqttCloud.connected() || mqttLocal.connected();
#else
  return mqttCloud.connected();
#endif
}

void showData() {
  char l1[40];
  char l2[40];
  char l3[40];
  char l4[40];
  char tb[12];
  char hb[12];
  char sb[12];
  char tm[16];
  char tag[8];
  struct tm t;
  bool tv = localNow(t);

  if (tv) {
    snprintf(l1, sizeof(l1), "%02d:%02d:%02d %-4s W%c M%c", t.tm_hour, t.tm_min, t.tm_sec,
             autoMode ? "AUTO" : "MAN", WiFi.status() == WL_CONNECTED ? '+' : '-', isMqttConnected() ? '+' : '-');
  } else {
    snprintf(l1, sizeof(l1), "--:--:-- %-4s W%c M%c",
             autoMode ? "AUTO" : "MAN", WiFi.status() == WL_CONNECTED ? '+' : '-', isMqttConnected() ? '+' : '-');
  }

  if (airValid && airTemperature > -20.0f && airTemperature < 80.0f) {
    snprintf(tb, sizeof(tb), "%5.1f", airTemperature);
  } else {
    snprintf(tb, sizeof(tb), "  ERR");
  }

  if (airValid && airHumValid && humTrusted) {
    snprintf(hb, sizeof(hb), "%5.1f%%", airHumidity);
  } else {
    snprintf(hb, sizeof(hb), "   ---");
  }
  snprintf(l2, sizeof(l2), "Suhu%sC RH%s", tb, hb);

  if (soilValid) {
    snprintf(sb, sizeof(sb), "%5.1f%%", soilHumidity);
  } else {
    snprintf(sb, sizeof(sb), "   ERR");
  }

  if (timerActive) {
    snprintf(tm, sizeof(tm), "T RUN  ");
  } else if (P[P_TIMER_ON] < 0.5f) {
    snprintf(tm, sizeof(tm), "T OFF  ");
  } else if (!tv) {
    snprintf(tm, sizeof(tm), "T --:--");
  } else {
    int m = nextSlotMinutes(t);
    if (m < 0) {
      snprintf(tm, sizeof(tm), "T --:--");
    } else {
      snprintf(tm, sizeof(tm), "T-%02d:%02d", m / 60, m % 60);
    }
  }
  snprintf(l3, sizeof(l3), "Tnh%s  %s", sb, tm);

  if (timerActive) {
    snprintf(tag, sizeof(tag), " TMR");
  } else if (!humTrusted) {
    snprintf(tag, sizeof(tag), " RH!");
  } else if (irrState == IRR_PULSE) {
    snprintf(tag, sizeof(tag), " IRG");
  } else if (irrState == IRR_SOAK) {
    snprintf(tag, sizeof(tag), " SOAK");
  } else {
    tag[0] = 0;
  }
  snprintf(l4, sizeof(l4), "P:%d H:%d S:%d C:%d%s",
           relayState[3] ? 1 : 0, relayState[0] ? 1 : 0, relayState[1] ? 1 : 0, relayState[2] ? 1 : 0, tag);

  printLine(0, l1);
  printLine(1, l2);
  printLine(2, l3);
  printLine(3, l4);
}

void topicOf(char *out, size_t n, const char *prefix, const char *sub) {
  snprintf(out, n, "%s/%s", prefix, sub);
}

void publishTelemetry() {
  if (!isMqttConnected()) {
    return;
  }
  JsonDocument doc;
  time_t nowT = time(nullptr);
  struct tm t;
  bool tv = localNow(t);

  if (nowT > 1700000000L) {
    doc["ts"] = (long)nowT;
  }
  doc["time_valid"] = tv;

  bool tempOk = airValid && airTemperature > -20.0f && airTemperature < 80.0f;
  bool humOk = airValid && airHumValid && humTrusted;
  bool soilOkRaw = soilValid && soilHumidity >= 0.0f && soilHumidity <= 100.0f;

  if (tempOk) {
    doc["air_temp"] = r1(airTemperature);
  }
  if (humOk) {
    doc["air_hum"] = r1(airHumidity);
  }
  if (soilOkRaw) {
    doc["soil_hum"] = r1(soilHumidity);
  }
  doc["air_valid"] = tempOk;
  doc["air_hum_valid"] = humOk;
  doc["soil_valid"] = soilOkRaw;

  JsonObject r = doc["relays"].to<JsonObject>();
  for (int i = 0; i < 4; i++) {
    r[relayNames[i]] = relayState[i];
  }

  doc["mode"] = autoMode ? "AUTO" : "MANUAL";
  doc["profile"] = profileNames[profileId];

  JsonObject sp = doc["setpoints"].to<JsonObject>();
  for (int i = 0; i < P_PRESET_COUNT; i++) {
    sp[paramDefs[i].key] = r1(P[i]);
  }

  JsonObject tm = doc["timer"].to<JsonObject>();
  for (int i = P_TIMER_ON; i < P_COUNT; i++) {
    tm[paramDefs[i].key] = (int)P[i];
  }
  tm["active"] = timerActive;
  if (tv) {
    int m = nextSlotMinutes(t);
    if (m >= 0) {
      tm["next_min"] = m;
    }
  }

  JsonObject irr = doc["irrigation"].to<JsonObject>();
  irr["state"] = irrState == IRR_PULSE ? "PULSE" : (irrState == IRR_SOAK ? "SOAK" : "IDLE");
  irr["pulses_h"] = pulsesLastHour(millis());
  irr["day_s"] = (int)(irrDayMs / 1000UL);

  JsonObject mist = doc["mist"].to<JsonObject>();
  mist["on"] = mistOn;
  mist["locked"] = mistLocked;

  doc["rssi"] = WiFi.RSSI();
  doc["uptime"] = (long)(millis() / 1000UL);

  char buf[1792];
  size_t n = serializeJson(doc, buf, sizeof(buf));
  if (n == 0 || n >= sizeof(buf)) {
    return;
  }
  char topic[96];
  if (mqttCloud.connected()) {
    topicOf(topic, sizeof(topic), PREFIX, "telemetry");
    mqttCloud.publish(topic, (const uint8_t *)buf, (unsigned int)n, true);
  }
#if ENABLE_DUAL_MQTT
  if (mqttLocal.connected()) {
    topicOf(topic, sizeof(topic), LOCAL_PREFIX, "telemetry");
    mqttLocal.publish(topic, (const uint8_t *)buf, (unsigned int)n, true);
  }
#endif
}

void trimInPlace(char *s) {
  size_t len = strlen(s);
  while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\r' || s[len - 1] == '\n' || s[len - 1] == '\t' || s[len - 1] == '"')) {
    s[--len] = 0;
  }
  size_t start = 0;
  while (s[start] == ' ' || s[start] == '\t' || s[start] == '"') {
    start++;
  }
  if (start > 0) {
    memmove(s, s + start, strlen(s + start) + 1);
  }
}

void setClockFromEpoch(unsigned long epoch) {
  if (timeValid() || epoch < 1700000000UL) {
    return;
  }
  struct timeval tv;
  tv.tv_sec = (time_t)epoch;
  tv.tv_usec = 0;
  settimeofday(&tv, nullptr);
  publishNow = true;
}

void handleMqttMessage(const char *expectedPrefix, char *topic, byte *payload, unsigned int len) {
  char body[512];
  unsigned int n = len < sizeof(body) - 1 ? len : sizeof(body) - 1;
  memcpy(body, payload, n);
  body[n] = 0;
  trimInPlace(body);

  size_t pl = strlen(expectedPrefix);
  if (strncmp(topic, expectedPrefix, pl) != 0 || topic[pl] != '/') {
    return;
  }
  const char *sub = topic + pl + 1;
  unsigned long now = millis();

  if (strncmp(sub, "cmd/relay/", 10) == 0) {
    if (autoMode) {
      return;
    }
    const char *name = sub + 10;
    for (int i = 0; i < 4; i++) {
      if (strcmp(name, relayNames[i]) == 0) {
        if (strcasecmp(body, "ON") == 0) {
          setRelay(i, true);
          manualOnAt[i] = now;
        } else if (strcasecmp(body, "OFF") == 0) {
          setRelay(i, false);
        } else {
          return;
        }
        publishNow = true;
      }
    }
  } else if (strcmp(sub, "cmd/mode") == 0) {
    if (strcasecmp(body, "AUTO") == 0) {
      setMode(true);
    } else if (strcasecmp(body, "MANUAL") == 0) {
      setMode(false);
    }
  } else if (strcmp(sub, "cmd/setpoint") == 0 || strcmp(sub, "cmd/timer") == 0 || strcmp(sub, "cmd/params") == 0) {
    if (applyParamsJson(body)) {
      publishNow = true;
    }
  } else if (strcmp(sub, "cmd/profile") == 0) {
    for (uint8_t i = 0; i < 3; i++) {
      if (strcasecmp(body, profileNames[i]) == 0) {
        applyProfile(i);
        publishNow = true;
      }
    }
  } else if (strcmp(sub, "cmd/time") == 0) {
    if (body[0] == '{') {
      JsonDocument doc;
      if (!deserializeJson(doc, body)) {
        setClockFromEpoch(doc["epoch"].as<unsigned long>());
      }
    } else {
      setClockFromEpoch(strtoul(body, nullptr, 10));
    }
  } else if (strcmp(sub, "cmd/timer/run") == 0) {
    if (autoMode) {
      if (strcasecmp(body, "ALL") == 0) {
        timerRun(false, now);
      } else {
        timerRun(true, now);
      }
    }
  }
}

void onCloudMessage(char *topic, byte *payload, unsigned int len) {
  handleMqttMessage(PREFIX, topic, payload, len);
}

#if ENABLE_DUAL_MQTT
void onLocalMessage(char *topic, byte *payload, unsigned int len) {
  handleMqttMessage(LOCAL_PREFIX, topic, payload, len);
}
#endif

void wifiTick(unsigned long now) {
  if (WiFi.status() == WL_CONNECTED) {
    return;
  }
  if ((now - lastWifiTry) >= WIFI_RETRY_MS) {
    lastWifiTry = now;
    WiFi.begin(WIFI_SSID, WIFI_PASS);
  }
}

#if ENABLE_NTP_BACKUP
bool syncNtp() {
  if (WiFi.status() != WL_CONNECTED) {
    return false;
  }
  Serial.println("[TIME] Menghubungi server NTP untuk kalibrasi jam (WIB / GMT+7)...");
  configTime(TZ_OFFSET_SEC, 0, NTP_SERVER_1, NTP_SERVER_2, NTP_SERVER_3);
  struct tm timeinfo;
  if (getLocalTime(&timeinfo, 4000)) {
    if (timeinfo.tm_year + 1900 >= 2024) {
      setenv("TZ", "WIB-7", 1);
      tzset();
      Serial.printf("[TIME] NTP berhasil disinkronkan (WIB): %04d-%02d-%02d %02d:%02d:%02d\n",
                    timeinfo.tm_year + 1900, timeinfo.tm_mon + 1, timeinfo.tm_mday,
                    timeinfo.tm_hour, timeinfo.tm_min, timeinfo.tm_sec);
      publishNow = true;
      return true;
    }
  }
  Serial.println("[TIME] Gagal mendapatkan respon dari server NTP");
  return false;
}

void ntpTick(unsigned long now) {
  static bool prevWifiConnected = false;
  static unsigned long lastHourlyNtp = 0;

  if (WiFi.status() != WL_CONNECTED) {
    prevWifiConnected = false;
    return;
  }

  if (!prevWifiConnected || (now - lastHourlyNtp >= 3600000UL)) {
    lastHourlyNtp = now;
    syncNtp();
  }
  prevWifiConnected = true;
}
#endif

void mqttClientTick(PubSubClient &client, const char *label, const char *clientPrefix,
                    const char *topicPrefix, const char *user, const char *pass,
                    unsigned long &lastTry, unsigned long &backoff, unsigned long now) {
  if (client.connected()) {
    client.loop();
    return;
  }
  if ((now - lastTry) < backoff) {
    return;
  }
  lastTry = now;

  char id[48];
  snprintf(id, sizeof(id), "%s-%s-%08X", clientPrefix, MQTT_DEVICE_ID,
           (unsigned int)(ESP.getEfuseMac() & 0xFFFFFFFFULL));
  char statusTopic[96];
  topicOf(statusTopic, sizeof(statusTopic), topicPrefix, "status");
  const char *u = strlen(user) ? user : nullptr;
  const char *p = strlen(pass) ? pass : nullptr;

  bool ok = client.connect(id, u, p, statusTopic, 1, true, "offline");
  if (ok) {
    backoff = 5000;
    client.publish(statusTopic, "online", true);
    char sub[96];
    topicOf(sub, sizeof(sub), topicPrefix, "cmd/#");
    client.subscribe(sub, 1);
    publishNow = true;
    Serial.printf("[MQTT %s] Terhubung (prefix: %s)\n", label, topicPrefix);
  } else {
    Serial.printf("[MQTT %s] Gagal konek rc=%d\n", label, client.state());
    backoff = backoff * 2;
    if (backoff > 60000) {
      backoff = 60000;
    }
  }
}

void mqttTick(unsigned long now) {
  if (WiFi.status() != WL_CONNECTED) {
    return;
  }
  mqttClientTick(mqttCloud, "CLOUD", "gh-cloud", PREFIX,
                 CLOUD_MQTT_USER, CLOUD_MQTT_PASS,
                 lastCloudMqttTry, cloudMqttBackoff, now);
#if ENABLE_DUAL_MQTT
  mqttClientTick(mqttLocal, "LOCAL", "gh-local", LOCAL_PREFIX,
                 LOCAL_MQTT_USER, LOCAL_MQTT_PASS,
                 lastLocalMqttTry, localMqttBackoff, now);
#endif
}

void setup() {
  for (int i = 0; i < 4; i++) {
    pinMode(relayPins[i], OUTPUT);
    digitalWrite(relayPins[i], RELAY_ACTIVE_LOW ? HIGH : LOW);
  }

  Serial.begin(115200);
  Serial2.begin(SENSOR_BAUD, SERIAL_8N1, SOIL_RX, SOIL_TX);
  Serial1.begin(SENSOR_BAUD, SERIAL_8N1, AIR_RX, AIR_TX);
  Wire.begin(SDA_PIN, SCL_PIN);
  Wire.setClock(100000);
  delay(1000);

  lcdInvalidate();
  int status = lcd.begin(LCD_COLS, LCD_ROWS);
  if (status) {
    Serial.printf("LCD init gagal, kode: %d\n", status);
    lcdOk = false;
  } else {
    lcdOk = true;
    lcd.backlight();
    lcd.clear();
    printLine(0, "Greenhouse Control");
    printLine(1, "Memulai...");
    delay(1500);
    lcd.clear();
    lcdInvalidate();
  }

  prefs.begin("gh", false);
  loadParams();

  unsigned long now = millis();
  irrDayStart = now;
  lastIrrOff = now - 3600000UL;
  mistReset();
  filterReset(fTemp);
  filterReset(fHum);
  filterReset(fSoil);

  setenv("TZ", "WIB-7", 1);
  tzset();

  WiFi.mode(WIFI_STA);
  WiFi.setAutoReconnect(true);
  WiFi.begin(WIFI_SSID, WIFI_PASS);
  lastWifiTry = stampOf(now);

#if MQTT_TLS
  cloudNet.setInsecure();
#endif
  mqttCloud.setServer(CLOUD_MQTT_HOST, CLOUD_MQTT_PORT);
  mqttCloud.setCallback(onCloudMessage);
  mqttCloud.setBufferSize(2048);
  mqttCloud.setKeepAlive(20);
  mqttCloud.setSocketTimeout(3);

#if ENABLE_DUAL_MQTT
  mqttLocal.setServer(LOCAL_MQTT_HOST, LOCAL_MQTT_PORT);
  mqttLocal.setCallback(onLocalMessage);
  mqttLocal.setBufferSize(2048);
  mqttLocal.setKeepAlive(20);
  mqttLocal.setSocketTimeout(3);
  Serial.printf("[MQTT] Mode: DUAL CLIENT AKTIF (Lokal: %s:%d [%s] + Cloud: %s:%d [%s])\n",
                LOCAL_MQTT_HOST, LOCAL_MQTT_PORT, LOCAL_PREFIX,
                CLOUD_MQTT_HOST, CLOUD_MQTT_PORT, PREFIX);
#else
  Serial.printf("[MQTT] Mode: CLOUD ONLY (%s:%d [%s])\n",
                CLOUD_MQTT_HOST, CLOUD_MQTT_PORT, PREFIX);
#endif

  lastRead = now;
  lastControl = now;
  lastLcd = now;
  lastLcdFull = now;
  lastPublish = now;
  lastSerial = now;
}

void loop() {
  unsigned long now = millis();

  wifiTick(now);
#if ENABLE_NTP_BACKUP
  ntpTick(now);
#endif
  mqttTick(now);

  if (now - lastRead >= READ_INTERVAL_MS) {
    lastRead = now;
    readSoil();
    readAir();
    ingestSensors();
  }

  now = millis();

  if (now - lastControl >= CONTROL_INTERVAL_MS) {
    unsigned long dt = now - lastControl;
    if (dt > 1000) {
      dt = 1000;
    }
    lastControl = now;
    controlTick(now, dt);
  }

  if (now - lastLcdFull >= LCD_REFRESH_MS) {
    lastLcdFull = now;
    lcdInvalidate();
  }

  if (now - lastLcd >= LCD_INTERVAL_MS) {
    lastLcd = now;
    showData();
  }

  if (now - lastSerial >= SERIAL_INTERVAL_MS) {
    lastSerial = now;
    Serial.printf("T:%.1f RH:%.1f(%s) Soil:%.1f | H:%d I:%d C:%d P:%d | %s %s | wifi:%d mqtt:%d time:%d\n",
                  airTemperature, airHumidity, humTrusted ? "ok" : "anomali", soilHumidity,
                  relayState[0] ? 1 : 0, relayState[1] ? 1 : 0, relayState[2] ? 1 : 0, relayState[3] ? 1 : 0,
                  autoMode ? "AUTO" : "MANUAL", profileNames[profileId],
                  WiFi.status() == WL_CONNECTED ? 1 : 0, isMqttConnected() ? 1 : 0, timeValid() ? 1 : 0);
  }

  if (publishNow || (now - lastPublish) >= PUBLISH_INTERVAL_MS) {
    publishNow = false;
    lastPublish = now;
    publishTelemetry();
  }
}