import crypto from "node:crypto";
import dgram from "node:dgram";
import { ServerNode } from "@matter/main";
import { ExtendedColorLightDevice } from "@matter/main/devices/extended-color-light";
import { ColorControlServer } from "@matter/main/behaviors/color-control";

const BULB_IP = process.env.BULB_IP || "192.168.1.246";
const BULB_MAC = (process.env.BULB_MAC || "a0:43:b0:47:64:72").replace(/[:-]/g, "");
const BULB_NAME = process.env.BULB_NAME || "Lampadario";
const MATTER_PORT = Number(process.env.MATTER_PORT || "5540");
const MATTER_PASSCODE = Number(process.env.MATTER_PASSCODE || "20202021");
const MATTER_DISCRIMINATOR = Number(process.env.MATTER_DISCRIMINATOR || "3840");

// --- Protocollo BroadLink LB1 (0x60C8, UDP porta 80) ---

const INIT_KEY = Buffer.from("097628343fe99e23765c1513accf8b02", "hex");
const INIT_IV = Buffer.from("562e17996d093d28ddb3ba695a2e6f58", "hex");
const MAC_BYTES = Buffer.from(BULB_MAC, "hex");

function aesCbc(buf, key, encrypt) {
  if (encrypt) {
    const pad = (16 - (buf.length % 16)) % 16;
    const padded = pad ? Buffer.concat([buf, Buffer.alloc(pad)]) : buf;
    const c = crypto.createCipheriv("aes-128-cbc", key, INIT_IV);
    c.setAutoPadding(false);
    return Buffer.concat([c.update(padded), c.final()]);
  } else {
    const d = crypto.createDecipheriv("aes-128-cbc", key, INIT_IV);
    d.setAutoPadding(false);
    return Buffer.concat([d.update(buf), d.final()]);
  }
}

function checksum(buf) {
  let sum = 0xbeaf;
  for (let i = 0; i < buf.length; i++) sum = (sum + buf[i]) & 0xffff;
  return sum;
}

function sendUdp(socket, ip, devType, cmd, payload, key, devId, counter) {
  return new Promise((resolve) => {
    const pad = (16 - (payload.length % 16)) % 16;
    const padded = pad ? Buffer.concat([payload, Buffer.alloc(pad)]) : payload;
    const pcs = checksum(padded);
    const enc = aesCbc(padded, key, true);

    const pkt = Buffer.alloc(0x38 + enc.length);
    Buffer.from("5aa5aa555aa5aa55", "hex").copy(pkt, 0);
    pkt.writeUInt16LE(devType, 0x24);
    pkt.writeUInt16LE(cmd, 0x26);
    pkt.writeUInt16LE(counter, 0x28);
    for (let i = 0; i < 6; i++) pkt[0x2a + i] = MAC_BYTES[5 - i];
    devId.copy(pkt, 0x30, 0, 4);
    pkt.writeUInt16LE(pcs, 0x34);
    enc.copy(pkt, 0x38);
    pkt.writeUInt16LE(checksum(pkt), 0x20);

    const timer = setTimeout(() => {
      socket.removeListener("message", onMsg);
      resolve(null);
    }, 1500);

    function onMsg(msg) {
      clearTimeout(timer);
      socket.removeListener("message", onMsg);
      if (msg.length < 0x38) return resolve(null);
      const err = msg.readInt16LE(0x22);
      if (err !== 0 || msg.length === 0x38) return resolve({ err, data: Buffer.alloc(0) });
      const dec = aesCbc(msg.subarray(0x38), key, false);
      resolve({ err, data: dec });
    }

    socket.on("message", onMsg);
    socket.send(pkt, 80, ip);
  });
}

async function broadlinkExchange(flag, jsonObj) {
  const socket = dgram.createSocket("udp4");
  try {
    const authPayload = Buffer.alloc(0x50);
    authPayload.fill(0x31, 0x04, 0x13);
    authPayload[0x1e] = 0x01;
    authPayload[0x2d] = 0x01;
    Buffer.from("DomusBridge").copy(authPayload, 0x30);

    const r1 = await sendUdp(socket, BULB_IP, 0x60c8, 0x65, authPayload, INIT_KEY, Buffer.alloc(4), 1);
    if (!r1 || r1.err !== 0 || r1.data.length < 0x14) return null;

    const devId = r1.data.subarray(0x00, 0x04);
    const sessionKey = r1.data.subarray(0x04, 0x14);

    const jsonBuf = Buffer.from(JSON.stringify(jsonObj), "utf8");
    const block = Buffer.alloc(14 + jsonBuf.length);
    block.writeUInt16LE(12 + jsonBuf.length, 0);
    block[2] = 0xa5; block[3] = 0xa5; block[4] = 0x5a; block[5] = 0x5a;
    block[8] = flag;
    block[9] = 0x0b;
    block.writeUInt16LE(jsonBuf.length, 10);
    jsonBuf.copy(block, 14);
    block.writeUInt16LE(checksum(block.subarray(2)), 6);

    const r2 = await sendUdp(socket, BULB_IP, 0x60c8, 0x6a, block, sessionKey, devId, 2);
    if (!r2 || r2.err !== 0 || r2.data.length < 14) return null;
    const jLen = r2.data.readUInt16LE(10);
    const str = r2.data.subarray(14, 14 + jLen).toString("utf8");
    return str ? JSON.parse(str) : {};
  } catch (e) {
    console.error("[BroadLink] Errore:", e.message);
    return null;
  } finally {
    socket.close();
  }
}

function hsvToRgb(hDeg, sPct) {
  const h = ((hDeg % 360) + 360) % 360 / 60;
  const s = Math.max(0, Math.min(1, sPct / 100));
  const i = Math.floor(h);
  const f = h - i;
  const p = 1 - s;
  const q = 1 - f * s;
  const t = 1 - (1 - f) * s;
  let r = 1, g = 1, b = 1;
  switch (i % 6) {
    case 0: r = 1; g = t; b = p; break;
    case 1: r = q; g = 1; b = p; break;
    case 2: r = p; g = 1; b = t; break;
    case 3: r = p; g = q; b = 1; break;
    case 4: r = t; g = p; b = 1; break;
    default: r = 1; g = p; b = q; break;
  }
  return {
    red: Math.round(r * 255),
    green: Math.round(g * 255),
    blue: Math.round(b * 255),
  };
}

// Stato locale coalesced (evita pacchetti multipli quando Alexa manda on + brightness + color insieme)
const state = {
  pwr: 0,
  brightness: 80,
  bulb_colormode: 1,
  colortemp: 3500,
  hue: 0,
  saturation: 100,
};

let flushTimer = null;
function scheduleFlush() {
  if (flushTimer) clearTimeout(flushTimer);
  flushTimer = setTimeout(async () => {
    flushTimer = null;
    const payload = { pwr: state.pwr };
    if (state.pwr === 1) {
      payload.brightness = Math.max(1, Math.min(100, Math.round(state.brightness)));
      payload.bulb_colormode = state.bulb_colormode;
      if (state.bulb_colormode === 1) {
        payload.colortemp = Math.max(2700, Math.min(6500, Math.round(state.colortemp)));
      } else {
        const rgb = hsvToRgb(state.hue, state.saturation);
        payload.hue = Math.round(state.hue) % 360;
        payload.saturation = Math.max(0, Math.min(100, Math.round(state.saturation)));
        payload.red = rgb.red;
        payload.green = rgb.green;
        payload.blue = rgb.blue;
      }
    }
    const ok = await broadlinkExchange(2, payload);
    console.log(`[BroadLink] Inviato ->`, payload, ok ? "OK" : "ERR");
  }, 80);
}

// --- Server Matter (porta UDP 5540, zero conflitto con Umbrel porta 80) ---

async function main() {
  const initial = await broadlinkExchange(1, {});
  if (initial) {
    state.pwr = initial.pwr ?? 0;
    state.brightness = initial.brightness ?? 80;
    state.bulb_colormode = initial.bulb_colormode ?? 1;
    state.colortemp = initial.colortemp ?? 3500;
    state.hue = initial.hue ?? 0;
    state.saturation = initial.saturation ?? 100;
    console.log(`[BroadLink] Connesso a ${BULB_IP} (${BULB_NAME}):`, initial);
  } else {
    console.log(`[BroadLink] Lampadina ${BULB_IP} non ha risposto allo startup, continuo comunque.`);
  }

  const LightType = ExtendedColorLightDevice.with(
    ColorControlServer.with("HueSaturation", "ColorTemperature")
  );

  const node = await ServerNode.create({
    id: "domus-lampadario-matter",
    network: { port: MATTER_PORT },
    commissioning: {
      passcode: MATTER_PASSCODE,
      discriminator: MATTER_DISCRIMINATOR,
    },
    productDescription: {
      name: BULB_NAME,
      deviceType: LightType.deviceType,
    },
    basicInformation: {
      vendorName: "Domus",
      vendorId: 0xfff1,
      nodeLabel: BULB_NAME,
      productName: BULB_NAME,
      productLabel: BULB_NAME,
      productId: 0x8001,
      serialNumber: BULB_MAC.toUpperCase(),
    },
  });

  const light = await node.add(LightType, {
    id: "lampadario",
    onOff: {
      onOff: state.pwr === 1,
    },
    levelControl: {
      currentLevel: Math.max(1, Math.min(254, Math.round((state.brightness / 100) * 254))),
    },
    colorControl: {
      colorMode: state.bulb_colormode === 1 ? 2 : 0,
      enhancedColorMode: state.bulb_colormode === 1 ? 2 : 0,
      colorTempPhysicalMinMireds: 154, // 6500K
      colorTempPhysicalMaxMireds: 370, // 2700K
      coupleColorTempToLevelMinMireds: 154,
      startUpColorTemperatureMireds: null,
      colorTemperatureMireds: Math.max(154, Math.min(370, Math.round(1_000_000 / Math.max(2700, state.colortemp)))),
      currentHue: Math.round((state.hue / 360) * 254) % 254,
      currentSaturation: Math.round((state.saturation / 100) * 254),
    },
  });

  light.events.onOff.onOff$Changed.on((on) => {
    state.pwr = on ? 1 : 0;
    scheduleFlush();
  });

  light.events.levelControl.currentLevel$Changed.on((level) => {
    if (typeof level === "number") {
      state.brightness = Math.max(1, Math.min(100, Math.round((level / 254) * 100)));
      scheduleFlush();
    }
  });

  light.events.colorControl.colorTemperatureMireds$Changed.on((mireds) => {
    if (typeof mireds === "number" && mireds > 0) {
      state.bulb_colormode = 1;
      state.colortemp = Math.max(2700, Math.min(6500, Math.round(1_000_000 / mireds)));
      scheduleFlush();
    }
  });

  light.events.colorControl.currentHue$Changed.on((hue) => {
    if (typeof hue === "number") {
      state.bulb_colormode = 0;
      state.hue = Math.round((hue / 254) * 360) % 360;
      scheduleFlush();
    }
  });

  light.events.colorControl.currentSaturation$Changed.on((sat) => {
    if (typeof sat === "number") {
      state.bulb_colormode = 0;
      state.saturation = Math.max(0, Math.min(100, Math.round((sat / 254) * 100)));
      scheduleFlush();
    }
  });

  await node.start();

  const { manualPairingCode, qrPairingCode } = node.state.commissioning.pairingCodes;
  console.log("====================================================");
  console.log(`  DOMUS MATTER BRIDGE ATTIVO: "${BULB_NAME}"`);
  console.log(`  CODICE MANUALE ALEXA (11 cifre): ${manualPairingCode}`);
  console.log(`  QR PAYLOAD: ${qrPairingCode}`);
  console.log("====================================================");
}

main().catch((err) => {
  console.error("Errore fatale:", err);
  process.exit(1);
});
