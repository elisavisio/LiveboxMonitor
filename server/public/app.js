(() => {
  'use strict';

  const ALL_DEVICES_KEY = '__ALL__';
  let graphRequestSeq = 0;

  const state = {
    overview: null,
    devices: [],
    topology: null,
    events: [],
    anomalies: [],
    anomalyConfig: null,
    filter: 'active_ip',
    sort: 'name',
    search: '',
    eventSearch: '',
    anomalyFilter: 'unacked',
    anomalySearch: '',
    selectedMac: null,
    graphHours: 24,
    graphDetail: null,
    sse: null,
    mapFilter: 'all',
    mapExpanded: false,
    mapView: { scale: 1, tx: 0, ty: 0 },
    mapBaseViewBox: { x: -460, y: -320, w: 920, h: 640 },
    mapDragMoved: false,
  };

  // ---------------- Utilities ----------------
  const $ = (id) => document.getElementById(id);

  function esc(str) {
    return String(str ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function formatRate(bps) {
    const bits = (Number(bps) || 0) * 8;
    if (bits >= 1e9) return (bits / 1e9).toFixed(2) + ' Gbps';
    if (bits >= 1e6) return (bits / 1e6).toFixed(2) + ' Mbps';
    if (bits >= 1e3) return (bits / 1e3).toFixed(1) + ' Kbps';
    return Math.round(bits) + ' bps';
  }

  function formatBytesRate(bps) {
    const b = Number(bps) || 0;
    if (b >= 1e9) return (b / 1e9).toFixed(2) + ' Go/s';
    if (b >= 1e6) return (b / 1e6).toFixed(1) + ' Mo/s';
    if (b >= 1e3) return (b / 1e3).toFixed(0) + ' Ko/s';
    return Math.round(b) + ' o/s';
  }

  function formatTime(ms) {
    if (!ms) return '—';
    const d = new Date(ms);
    return d.toLocaleTimeString('fr-FR', { hour: '2-digit', minute: '2-digit', second: '2-digit' });
  }

  function formatDateTime(ms) {
    if (!ms) return '—';
    const d = new Date(ms);
    return d.toLocaleString('fr-FR', {
      day: '2-digit',
      month: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
    });
  }

  function ipToNum(ip) {
    if (!ip) return Number.MAX_SAFE_INTEGER;
    const parts = ip.split('.').map(Number);
    if (parts.length !== 4 || parts.some(Number.isNaN)) return Number.MAX_SAFE_INTEGER;
    return (((parts[0] * 256 + parts[1]) * 256 + parts[2]) * 256) + parts[3];
  }

  function linkColor(linkType) {
    switch (linkType) {
      case 'eth': return '#06b6d4';
      case 'wifi6': return '#a855f7';
      case 'wifi5': return '#ff7900';
      case 'wifi24': return '#22c55e';
      case 'guest': return '#f43f5e';
      default: return '#94a3b8';
    }
  }

  function linkBadge(d) {
    const lt = d.linkType || 'eth';
    const label = d.interfaceName || (lt === 'eth' ? 'Ethernet' : 'Wi-Fi');
    const rssi = d.rssi != null ? ` · ${d.rssi} dBm` : '';
    const speed = d.linkSpeedMbps ? ` · ${d.linkSpeedMbps} Mb/s` : '';
    const cls = lt === 'eth' ? 'pill-cyan' : (lt === 'wifi6' ? 'pill-purple' : 'pill-amber');
    const icon = lt === 'eth' ? '🔌' : '📶';
    return `<span class="pill ${cls}">${icon} ${esc(label)}${esc(rssi)}${esc(speed)}</span>`;
  }

  function toast(message, alert = false) {
    const el = document.createElement('div');
    el.className = 'toast' + (alert ? ' toast-alert' : '');
    el.textContent = message;
    $('toast-container').appendChild(el);
    setTimeout(() => el.remove(), 5500);
  }

  const BASE_PATH = String(window.__LBM_BASE_PATH__ || '').replace(/\/+$/, '');

  async function api(path, options = {}) {
    const res = await fetch(`${BASE_PATH}${path}`, {
      headers: { 'Content-Type': 'application/json', ...(options.headers || {}) },
      ...options,
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
    return data;
  }

  // ---------------- Theme & Tabs ----------------
  function initTheme() {
    const saved = localStorage.getItem('lbm_theme') || 'dark';
    document.documentElement.setAttribute('data-theme', saved);
    $('btn-theme').textContent = saved === 'dark' ? '☀️ Clair' : '🌙 Sombre';
    $('btn-theme').addEventListener('click', () => {
      const next = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
      document.documentElement.setAttribute('data-theme', next);
      localStorage.setItem('lbm_theme', next);
      $('btn-theme').textContent = next === 'dark' ? '☀️ Clair' : '🌙 Sombre';
      renderTopologySvg();
      if (state.graphDetail) renderCharts();
    });
  }

  function switchTab(name) {
    if (name !== 'topology' && state.mapExpanded) {
      state.mapExpanded = false;
      const mapCard = $('map-card');
      if (mapCard) mapCard.classList.remove('is-expanded');
      const expandLabel = $('map-expand-label');
      if (expandLabel) expandLabel.textContent = 'Agrandir';
    }
    document.querySelectorAll('.tab').forEach((t) => t.classList.toggle('active', t.dataset.tab === name));
    document.querySelectorAll('.tab-panel').forEach((p) => p.classList.toggle('active', p.id === `tab-${name}`));
    if (name === 'graphs') {
      loadSelectedDeviceGraphs();
    } else if (name === 'anomalies') {
      loadAnomalies();
    } else if (name === 'events') {
      loadEvents();
    } else if (name === 'config') {
      loadConfig();
    }
  }

  function openDeviceGraphs(mac) {
    state.selectedMac = mac;
    state.graphDetail = null;
    populateGraphDevicePicker();
    renderGraphMeta();
    switchTab('graphs');
  }

  function openGlobalBandwidthGraph() {
    state.selectedMac = ALL_DEVICES_KEY;
    state.graphDetail = null;
    populateGraphDevicePicker();
    renderGraphMeta();
    switchTab('graphs');
  }

  // ---------------- Overview & KPIs ----------------
  function renderOverview() {
    const ov = state.overview;
    if (!ov) return;
    const s = ov.stats || {};
    if (ov.version && $('app-version')) {
      $('app-version').textContent = `v${ov.version}`;
    }
    $('header-subtitle').textContent = `${ov.liveboxModel || 'Livebox'} (${ov.liveboxIp || '—'}) · ${ov.statusMessage || ''}`;
    $('btn-sim-device').classList.toggle('hidden', !ov.demoMode);
    if ($('btn-sim-anomaly')) {
      $('btn-sim-anomaly').classList.toggle('hidden', !ov.demoMode);
    }

    $('kpi-active').textContent = s.activeWithIp ?? 0;
    $('kpi-active-sub').textContent = `${s.wifiActive ?? 0} Wi-Fi · ${s.ethActive ?? 0} Ethernet`;
    $('kpi-known').textContent = s.knownDevices ?? 0;
    $('kpi-total-sub').textContent = `${s.totalDevices ?? 0} appareils au total`;
    $('kpi-unknown').textContent = s.unknownDevices ?? 0;
    $('kpi-unknown-sub').textContent = `${s.activeUnknownDevices ?? 0} actif(s) actuellement`;
    $('kpi-bandwidth').textContent = `↓ ${formatRate(s.totalRxBytesPerSec)}`;
    $('kpi-bw-sub').textContent = `${formatBytesRate(s.totalRxBytesPerSec)} · ↑ ${formatRate(s.totalTxBytesPerSec)}`;
    $('kpi-events').textContent = ov.eventsReceived ?? 0;
    $('kpi-wan-sub').textContent = `WAN : ${ov.wanState || '—'} ${ov.wanIp ? '(' + ov.wanIp + ')' : ''}`;

    const unkBadge = $('tab-unknown-badge');
    const unk = s.unknownDevices || 0;
    unkBadge.textContent = unk;
    unkBadge.classList.toggle('hidden', unk === 0);

    const anomBadge = $('tab-anomalies-badge');
    if (anomBadge) {
      const unacked = s.unacknowledgedAnomalies || 0;
      anomBadge.textContent = unacked;
      anomBadge.classList.toggle('hidden', unacked === 0);
    }
  }

  // ---------------- Topology SVG Map + Connection Tree ----------------
  function hasIpAddress(node) {
    return Boolean(node && node.ipAddress && String(node.ipAddress).trim() !== '');
  }

  function filterTopologyWithIp(root) {
    if (!root) return null;
    function filterNode(node) {
      const filteredKids = (node.children || []).map(filterNode).filter(Boolean);
      if (node.role === 'livebox') {
        return { ...node, children: filteredKids };
      }
      if (node.role === 'repeater') {
        if (hasIpAddress(node) || filteredKids.length > 0) {
          return { ...node, children: filteredKids };
        }
        return null;
      }
      // Leaf device: only keep if it has an IP address
      if (!hasIpAddress(node)) return null;
      return { ...node, children: filteredKids };
    }
    return filterNode(root);
  }

  const MAP_FILTER_LABELS = {
    all: '',
    active: 'Actifs',
    offline: 'Déconnectés',
    eth: 'Ethernet',
    wifi6: 'Wi-Fi 6 GHz',
    wifi5: 'Wi-Fi 5 GHz',
    wifi24: 'Wi-Fi 2.4 GHz',
    guest: 'Invité',
    known: 'Connus',
    unknown: 'Inconnus',
  };

  function matchesMapFilter(node, filterKey) {
    if (!filterKey || filterKey === 'all') return true;
    switch (filterKey) {
      case 'active': return Boolean(node.active);
      case 'offline': return !node.active;
      case 'eth': return node.linkType === 'eth';
      case 'wifi6': return node.linkType === 'wifi6';
      case 'wifi5': return node.linkType === 'wifi5';
      case 'wifi24': return node.linkType === 'wifi24';
      case 'guest': return node.linkType === 'guest';
      case 'known': return node.trust === 'known';
      case 'unknown': return node.trust === 'unknown';
      default: return true;
    }
  }

  function filterTopologyForMap(root, filterKey) {
    const withIp = filterTopologyWithIp(root);
    if (!withIp || !filterKey || filterKey === 'all') return withIp;
    function walk(node) {
      const kids = (node.children || []).map(walk).filter(Boolean);
      if (node.role === 'livebox') {
        return { ...node, children: kids };
      }
      if (node.role === 'repeater') {
        if (kids.length > 0 || matchesMapFilter(node, filterKey)) {
          return { ...node, children: kids };
        }
        return null;
      }
      return matchesMapFilter(node, filterKey) ? { ...node, children: kids } : null;
    }
    return walk(withIp);
  }

  function getSignalQuality(node) {
    if (!node.active) {
      return { label: 'Déconnecté', dots: 0, color: '#94a3b8' };
    }
    if (node.linkType === 'eth') {
      const spd = node.linkSpeedMbps
        ? (node.linkSpeedMbps >= 1000
          ? `${(node.linkSpeedMbps / 1000).toFixed(node.linkSpeedMbps % 1000 === 0 ? 0 : 1)} Gb/s`
          : `${node.linkSpeedMbps} Mb/s`)
        : 'Ethernet';
      return { label: spd, dots: 4, color: linkColor('eth') };
    }
    if (node.rssi != null) {
      const r = Number(node.rssi);
      if (r >= -55) return { label: 'Excellente', dots: 4, color: '#22c55e' };
      if (r >= -67) return { label: 'Bonne', dots: 3, color: '#22c55e' };
      if (r >= -75) return { label: 'Moyenne', dots: 2, color: '#f59e0b' };
      return { label: 'Faible', dots: 1, color: '#ef4444' };
    }
    return { label: 'Connecté', dots: 4, color: linkColor(node.linkType) };
  }

  function classifyDeviceIcon(node) {
    if (node.role === 'livebox') return 'livebox';
    if (node.role === 'repeater') return 'repeater';
    const text = `${node.deviceType || ''} ${node.name || ''} ${node.vendor || ''}`.toLowerCase();
    if (/(watch|garmin|fitbit)/.test(text)) return 'watch';
    if (/(automobile|voiture|tesla|peugeot|renault|bmw|audi|mercedes|volkswagen|\bcar\b)/.test(text)) return 'car';
    if (/(cam|ring|interphone|arlo|reolink|eufy|tapo|doorbell|blink)/.test(text)) return 'camera';
    if (/(ipad|tablet|\btab\b|surface\s*go)/.test(text)) return 'tablet';
    if (/(iphone|pixel|galaxy|\bsmartphone\b|\bmobile\b|\bphone\b|oneplus|redmi)/.test(text)) return 'phone';
    if (/(macbook|chromebook|laptop|thinkpad|dell|acer|asus|lenovo|imac|mac\s*mini|mac\s*studio|minipc|\bpc\b|computer|desktop|workstation|ubuntu|windows)/.test(text)) return 'laptop';
    if (/(roborock|dreame|roomba|vacuum|mower|aspirateur|tondeuse|ecovacs)/.test(text)) return 'robot';
    if (/(lavevaisselle|lave-vaisselle|lave-linge|dishwasher|washer|dryer|fridge|refrigerat|oven|probreeze|purif|humidif)/.test(text)) return 'appliance';
    if (/(ruban|\bled\b|hue|lampe|light|bulb|wled|lifx|nanoleaf|wiz)/.test(text)) return 'light';
    if (/(plug|prise|chevet|shelly|meross|kasa|socket|switch\s*smart)/.test(text)) return 'plug';
    if (/(sonos|homepod|echo|alexa|bose|oasis|speaker|enceinte|nest\s*audio|marshall)/.test(text)) return 'speaker';
    if (/(apple\s*tv|appletv|chromecast|firetv|decodeur|décodeur|shield|roku|projector|bravia|oled|qled|\btv\b|television)/.test(text)) return 'tv';
    if (/(nas|synology|qnap|openvault|truenas|server|proxmox|raspberry|homelab|unraid|docker)/.test(text)) return 'nas';
    if (/(ps5|ps4|playstation|xbox|nintendo|\bswitch\b|steam\s*deck|console)/.test(text)) return 'gamepad';
    if (/(printer|imprimante|epson|canon|brother|\bhp\b|xerox|brw[0-9a-f]{6})/.test(text)) return 'printer';
    if (/(belkin|unifi|ubiquiti|access\s*point|extender|\bap\b|bridge)/.test(text)) return 'wifi_ap';
    if (/(netatmo|velux|somfy|aqara|esp32|esp8266|iot|capteur|sensor|thermostat|tado|zigbee|home\s*assistant|xiaomi|smart|domot)/.test(text)) return 'smarthome';
    return 'unknown';
  }

  function renderDeviceIconSvg(node, strokeColor, isLight) {
    const kind = classifyDeviceIcon(node);
    const s = strokeColor;
    switch (kind) {
      case 'livebox': {
        const bodyFill = isLight ? '#4b5563' : '#334155';
        const bodyShade = isLight ? '#374151' : '#1e293b';
        return `
          <rect x="-15" y="-15" width="30" height="30" rx="5.5" fill="${bodyFill}" stroke="${bodyShade}" stroke-width="1.2"/>
          <line x1="-15" y1="0" x2="15" y2="0" stroke="${bodyShade}" stroke-width="1.4"/>
          <rect x="-4" y="-3" width="8" height="6" rx="1.2" fill="${bodyShade}"/>
          <circle cx="0" cy="0" r="1.4" fill="#ff7900"/>
        `;
      }
      case 'repeater': {
        const boxFill = node.active ? (isLight ? '#111827' : '#e2e8f0') : s;
        const innerStroke = node.active ? (isLight ? '#ffffff' : '#0f172a') : (isLight ? '#ffffff' : '#172030');
        const genMatch = (node.name || '').match(/wi-?fi\s*([67])/i);
        const gen = genMatch ? genMatch[1] : '';
        return `
          <rect x="-11" y="-10" width="22" height="19" rx="3.5" fill="${boxFill}"/>
          <path d="M -5.5 2.5 A 7 7 0 0 1 5.5 2.5" fill="none" stroke="${innerStroke}" stroke-width="1.6" stroke-linecap="round"/>
          <path d="M -3 5 A 4 4 0 0 1 3 5" fill="none" stroke="${innerStroke}" stroke-width="1.5" stroke-linecap="round"/>
          <circle cx="0" cy="6.8" r="1.1" fill="${innerStroke}"/>
          ${gen ? `<text x="0" y="-2.5" text-anchor="middle" fill="${innerStroke}" font-size="8.5" font-weight="800">${gen}</text>` : `<path d="M -8 -0.5 A 10.5 10.5 0 0 1 8 -0.5" fill="none" stroke="${innerStroke}" stroke-width="1.6" stroke-linecap="round"/>`}
        `;
      }
      case 'phone':
        return `
          <rect x="-5.5" y="-9.5" width="11" height="19" rx="2.2" fill="none" stroke="${s}" stroke-width="1.7"/>
          <line x1="-2" y1="-6.8" x2="2" y2="-6.8" stroke="${s}" stroke-width="1.2" stroke-linecap="round"/>
          <circle cx="0" cy="6.8" r="1" fill="${s}"/>
        `;
      case 'tablet':
        return `
          <rect x="-7.5" y="-9.5" width="15" height="19" rx="2.2" fill="none" stroke="${s}" stroke-width="1.7"/>
          <circle cx="0" cy="6.8" r="1" fill="${s}"/>
        `;
      case 'watch':
        return `
          <rect x="-3.5" y="-10.5" width="7" height="3.5" rx="1" fill="none" stroke="${s}" stroke-width="1.4"/>
          <rect x="-3.5" y="7" width="7" height="3.5" rx="1" fill="none" stroke="${s}" stroke-width="1.4"/>
          <rect x="-6" y="-6.8" width="12" height="13.6" rx="3" fill="none" stroke="${s}" stroke-width="1.7"/>
          <path d="M 0 -3 V 0.5 L 2.5 2" fill="none" stroke="${s}" stroke-width="1.4" stroke-linecap="round"/>
        `;
      case 'laptop':
        return `
          <rect x="-8.5" y="-7.5" width="17" height="11.5" rx="1.8" fill="none" stroke="${s}" stroke-width="1.6"/>
          <path d="M -11 6.8 H 11" stroke="${s}" stroke-width="1.9" stroke-linecap="round"/>
        `;
      case 'tv':
        return `
          <rect x="-10" y="-7.5" width="20" height="13" rx="2" fill="none" stroke="${s}" stroke-width="1.7"/>
          <line x1="-4.5" y1="8.5" x2="4.5" y2="8.5" stroke="${s}" stroke-width="1.7" stroke-linecap="round"/>
          <line x1="0" y1="5.5" x2="0" y2="8.5" stroke="${s}" stroke-width="1.5"/>
        `;
      case 'nas':
        return `
          <rect x="-8.5" y="-8.5" width="17" height="7" rx="1.6" fill="none" stroke="${s}" stroke-width="1.6"/>
          <rect x="-8.5" y="1.5" width="17" height="7" rx="1.6" fill="none" stroke="${s}" stroke-width="1.6"/>
          <circle cx="5" cy="-5" r="1.2" fill="${s}"/>
          <circle cx="5" cy="5" r="1.2" fill="${s}"/>
          <line x1="-5.5" y1="-5" x2="0.5" y2="-5" stroke="${s}" stroke-width="1.4" stroke-linecap="round"/>
          <line x1="-5.5" y1="5" x2="0.5" y2="5" stroke="${s}" stroke-width="1.4" stroke-linecap="round"/>
        `;
      case 'camera':
        return `
          <circle cx="0" cy="-1.5" r="6.8" fill="none" stroke="${s}" stroke-width="1.7"/>
          <circle cx="0" cy="-1.5" r="2.7" fill="${s}"/>
          <path d="M -5 8.5 H 5 M 0 5.5 V 8.5" stroke="${s}" stroke-width="1.6" stroke-linecap="round"/>
        `;
      case 'light':
        return `
          <path d="M -4.2 3.5 A 6.2 6.2 0 1 1 4.2 3.5 C 3.4 4.5 3.2 5.4 3 6.5 H -3 C -3.2 5.4 -3.4 4.5 -4.2 3.5 Z" fill="none" stroke="${s}" stroke-width="1.6" stroke-linejoin="round"/>
          <line x1="-2.5" y1="9.2" x2="2.5" y2="9.2" stroke="${s}" stroke-width="1.6" stroke-linecap="round"/>
        `;
      case 'plug':
        return `
          <circle cx="0" cy="0" r="8.5" fill="none" stroke="${s}" stroke-width="1.6"/>
          <circle cx="-3.2" cy="0" r="1.5" fill="${s}"/>
          <circle cx="3.2" cy="0" r="1.5" fill="${s}"/>
          <circle cx="0" cy="-4.2" r="1" fill="${s}"/>
        `;
      case 'speaker':
        return `
          <rect x="-6.5" y="-9.5" width="13" height="19" rx="3" fill="none" stroke="${s}" stroke-width="1.6"/>
          <circle cx="0" cy="-4.5" r="1.6" fill="${s}"/>
          <circle cx="0" cy="3" r="3.6" fill="none" stroke="${s}" stroke-width="1.5"/>
        `;
      case 'robot':
        return `
          <circle cx="0" cy="0" r="8.5" fill="none" stroke="${s}" stroke-width="1.7"/>
          <circle cx="0" cy="-2" r="2.6" fill="${s}"/>
          <path d="M -5.5 3.5 A 6.2 6.2 0 0 0 5.5 3.5" fill="none" stroke="${s}" stroke-width="1.4" stroke-linecap="round"/>
        `;
      case 'appliance':
        return `
          <rect x="-8" y="-9" width="16" height="18" rx="2.2" fill="none" stroke="${s}" stroke-width="1.6"/>
          <line x1="-8" y1="-4" x2="8" y2="-4" stroke="${s}" stroke-width="1.3"/>
          <circle cx="0" cy="2.5" r="3.8" fill="none" stroke="${s}" stroke-width="1.5"/>
          <circle cx="4.5" cy="-6.5" r="1" fill="${s}"/>
        `;
      case 'car':
        return `
          <path d="M -9 2 L -7 -4.5 Q -6.3 -6.5 -4.2 -6.5 H 4.2 Q 6.3 -6.5 7 -4.5 L 9 2 V 6.5 H 6.5 V 4.8 H -6.5 V 6.5 H -9 Z" fill="none" stroke="${s}" stroke-width="1.5" stroke-linejoin="round"/>
          <circle cx="-5.5" cy="1.8" r="1.3" fill="${s}"/>
          <circle cx="5.5" cy="1.8" r="1.3" fill="${s}"/>
        `;
      case 'gamepad':
        return `
          <path d="M -7 -4.5 H 7 Q 10 -4.5 10.5 0 L 11 4.5 Q 11 7 8.5 7 L 5.5 4.2 H -5.5 L -8.5 7 Q -11 7 -11 4.5 L -10.5 0 Q -10 -4.5 -7 -4.5 Z" fill="none" stroke="${s}" stroke-width="1.5" stroke-linejoin="round"/>
          <line x1="-5.5" y1="-1" x2="-5.5" y2="2" stroke="${s}" stroke-width="1.4"/>
          <line x1="-7" y1="0.5" x2="-4" y2="0.5" stroke="${s}" stroke-width="1.4"/>
          <circle cx="5" cy="-0.5" r="1.1" fill="${s}"/>
          <circle cx="7.2" cy="1.3" r="1.1" fill="${s}"/>
        `;
      case 'printer':
        return `
          <rect x="-5.5" y="-9" width="11" height="5" rx="1" fill="none" stroke="${s}" stroke-width="1.5"/>
          <rect x="-9" y="-4" width="18" height="9" rx="2" fill="none" stroke="${s}" stroke-width="1.6"/>
          <rect x="-5" y="2" width="10" height="6.5" rx="1" fill="var(--map-node-bg)" stroke="${s}" stroke-width="1.4"/>
        `;
      case 'wifi_ap':
        return `
          <path d="M -8.5 -2.5 A 12 12 0 0 1 8.5 -2.5" fill="none" stroke="${s}" stroke-width="1.8" stroke-linecap="round"/>
          <path d="M -5.5 1.2 A 7.8 7.8 0 0 1 5.5 1.2" fill="none" stroke="${s}" stroke-width="1.8" stroke-linecap="round"/>
          <path d="M -2.5 4.5 A 3.8 3.8 0 0 1 2.5 4.5" fill="none" stroke="${s}" stroke-width="1.8" stroke-linecap="round"/>
          <circle cx="0" cy="7.5" r="1.5" fill="${s}"/>
        `;
      case 'smarthome':
        return `
          <path d="M -9 0 L 0 -8.5 L 9 0" fill="none" stroke="${s}" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>
          <path d="M -6.8 -1.5 V 7.8 H 6.8 V -1.5" fill="none" stroke="${s}" stroke-width="1.6" stroke-linejoin="round"/>
          <circle cx="0" cy="3" r="2" fill="${s}"/>
        `;
      case 'unknown':
      default:
        return `
          <circle cx="0" cy="0" r="8.5" fill="${s}" opacity="0.9"/>
          <text x="0" y="3.8" text-anchor="middle" fill="var(--map-node-bg)" font-size="11.5" font-weight="800">?</text>
        `;
    }
  }

  function sortTopoChildren(list) {
    return list.slice().sort((a, b) => {
      if (Boolean(a.active) !== Boolean(b.active)) return a.active ? -1 : 1;
      const lt = (a.linkType || '').localeCompare(b.linkType || '');
      if (lt !== 0) return lt;
      return (a.name || '').localeCompare(b.name || '', 'fr', { sensitivity: 'base' });
    });
  }

  function computeRadialLayout(root) {
    const positions = new Map();
    const links = [];
    const allItems = [];

    const rootPos = { x: 0, y: 0, fixed: true, radius: 34 };
    positions.set(root.id, rootPos);
    allItems.push({ node: root, pos: rootPos, parentId: null });

    const directChildren = root.children || [];
    const repeaters = sortTopoChildren(directChildren.filter((c) => c.role === 'repeater'));
    const directDevices = sortTopoChildren(directChildren.filter((c) => c.role !== 'repeater'));

    // Helper to flatten any grandchildren under a repeater
    function collectRepeaterLeaves(rep) {
      const out = [];
      (rep.children || []).forEach((child) => {
        out.push(child);
        if (child.children && child.children.length > 0) {
          child.children.forEach((gc) => out.push(gc));
        }
      });
      return sortTopoChildren(out);
    }

    const repEntries = repeaters.map((rep) => ({
      rep,
      leaves: collectRepeaterLeaves(rep),
    }));

    // 1. Place direct devices around Livebox, reserving corridors for repeaters
    let directMaxR = 145;
    if (repeaters.length === 0) {
      const n = directDevices.length;
      if (n > 0) {
        const stagger = n > 12;
        const baseR = Math.max(168, (n * (stagger ? 66 : 104)) / (2 * Math.PI));
        directMaxR = baseR + (stagger ? 32 : 0);
        directDevices.forEach((d, i) => {
          const angle = -Math.PI / 2 + (i * 2 * Math.PI) / n;
          const r = stagger ? (i % 2 === 0 ? baseR - 18 : baseR + 32) : baseR;
          const pos = { x: Math.cos(angle) * r, y: Math.sin(angle) * r, fixed: false, radius: 20 };
          positions.set(d.id, pos);
          links.push({ parent: root, child: d });
          allItems.push({ node: d, pos, parentId: root.id });
        });
      }
    } else {
      // Choose aesthetically balanced repeater angles (matching Orange map for 2 repeaters: top-right & bottom-left)
      const k = repEntries.length;
      const repAngles = [];
      if (k === 1) {
        repAngles.push(-0.65); // ~ -37 deg (top-right)
      } else if (k === 2) {
        repAngles.push(-0.72, 2.42); // top-right (-41°) and bottom-left (+139°)
      } else {
        for (let i = 0; i < k; i++) {
          let a = -0.68 + (i * 2 * Math.PI) / k;
          while (a > Math.PI) a -= 2 * Math.PI;
          repAngles.push(a);
        }
      }

      // Sort repeater indices by angle so gaps between consecutive repeaters are well-ordered
      const indexedAngles = repAngles.map((a, idx) => ({ a, idx })).sort((x, y) => x.a - y.a);
      const corridor = Math.min(0.36, (Math.PI / k) * 0.35);

      const gaps = [];
      for (let i = 0; i < k; i++) {
        const a1 = indexedAngles[i].a;
        const a2 = i + 1 < k ? indexedAngles[i + 1].a : indexedAngles[0].a + 2 * Math.PI;
        const start = a1 + corridor;
        const end = a2 - corridor;
        const span = Math.max(0.15, end - start);
        gaps.push({ start, end, span, count: 0 });
      }

      const nDirect = directDevices.length;
      if (nDirect > 0) {
        const totalSpan = gaps.reduce((s, g) => s + g.span, 0);
        // Allocate direct devices proportionally to gap angular width
        let assigned = 0;
        const remainders = gaps.map((g, idx) => {
          const exact = (nDirect * g.span) / totalSpan;
          const base = Math.floor(exact);
          g.count = base;
          assigned += base;
          return { idx, rem: exact - base };
        });
        remainders.sort((a, b) => b.rem - a.rem);
        for (let i = 0; i < nDirect - assigned; i++) {
          gaps[remainders[i].idx].count++;
        }

        // Compute smallest angular step among gaps with devices
        let minStep = Math.PI;
        gaps.forEach((g) => {
          if (g.count > 0) {
            minStep = Math.min(minStep, g.span / g.count);
          }
        });
        const staggerDirect = minStep < 0.48;
        const baseDirectR = Math.max(
          158,
          Math.min(245, (staggerDirect ? 74 : 102) / Math.max(0.28, 2 * Math.sin(minStep / 2)))
        );
        directMaxR = baseDirectR + (staggerDirect ? 28 : 0);

        let devCursor = 0;
        gaps.forEach((g) => {
          for (let j = 0; j < g.count; j++) {
            const d = directDevices[devCursor++];
            const angle = g.start + ((j + 0.5) * g.span) / g.count;
            const r = staggerDirect ? (j % 2 === 0 ? baseDirectR - 14 : baseDirectR + 28) : baseDirectR;
            const pos = { x: Math.cos(angle) * r, y: Math.sin(angle) * r, fixed: false, radius: 20 };
            positions.set(d.id, pos);
            links.push({ parent: root, child: d });
            allItems.push({ node: d, pos, parentId: root.id });
          }
        });
      } else {
        directMaxR = 90;
      }

      // 2. Place each repeater & fan its child devices outward
      repEntries.forEach(({ rep, leaves }, idx) => {
        const angle = repAngles[idx];
        const m = leaves.length;
        const spread = m <= 1 ? 0 : (m === 2 ? 1.25 : Math.min(4.4, 0.95 + (m - 1) * 0.45));
        const staggerLeaves = m > 6;
        let rSub = 148;
        if (m >= 2) {
          const stepA = spread / (m - 1);
          const denom = staggerLeaves ? 2 * Math.sin(Math.min(Math.PI / 2, stepA)) : 2 * Math.sin(stepA / 2);
          rSub = Math.max(148, Math.min(280, (staggerLeaves ? 116 : 108) / Math.max(0.28, denom)));
        }
        const outerBonus = staggerLeaves ? 58 : (m > 4 ? 18 : 0);
        const inwardReach = spread > Math.PI
          ? (rSub + outerBonus) * Math.abs(Math.cos(spread / 2))
          : 0;
        const repDist = Math.max(265, directMaxR + inwardReach + 120);

        const repPos = {
          x: Math.cos(angle) * repDist,
          y: Math.sin(angle) * repDist,
          fixed: true,
          radius: 25,
        };
        positions.set(rep.id, repPos);
        links.push({ parent: root, child: rep });
        allItems.push({ node: rep, pos: repPos, parentId: root.id });

        leaves.forEach((leaf, j) => {
          const leafAngle = m === 1 ? angle : angle - spread / 2 + (j * spread) / (m - 1);
          const rLeaf = staggerLeaves
            ? (j % 2 === 0 ? rSub : rSub + 58)
            : (m > 4 && j % 2 === 1 ? rSub + 18 : rSub);
          const leafPos = {
            x: repPos.x + Math.cos(leafAngle) * rLeaf,
            y: repPos.y + Math.sin(leafAngle) * rLeaf,
            fixed: false,
            radius: 20,
          };
          positions.set(leaf.id, leafPos);
          links.push({ parent: rep, child: leaf });
          allItems.push({ node: leaf, pos: leafPos, parentId: rep.id });
        });
      });
    }

    // 3. Gentle elliptical collision relaxation so circles + top/bottom labels never overlap
    for (let iter = 0; iter < 40; iter++) {
      let moved = false;
      for (let i = 0; i < allItems.length; i++) {
        for (let j = i + 1; j < allItems.length; j++) {
          const A = allItems[i].pos;
          const B = allItems[j].pos;
          if (A.fixed && B.fixed) continue;
          const extra = (A.radius + B.radius - 40) * 1.15;
          const minDx = 110 + extra;
          const minDy = 92 + extra;
          let dx = B.x - A.x;
          let dy = B.y - A.y;
          if (Math.abs(dx) < 0.01 && Math.abs(dy) < 0.01) {
            dx = 0.5;
            dy = 0.5;
          }
          const nx = dx / minDx;
          const ny = dy / minDy;
          const dist = Math.hypot(nx, ny);
          if (dist < 1.0 && dist > 0.0001) {
            const overlap = (1.0 - dist) * 0.48;
            const pushX = (nx / dist) * overlap * minDx;
            const pushY = (ny / dist) * overlap * minDy;
            if (!A.fixed && !B.fixed) {
              A.x -= pushX * 0.5;
              A.y -= pushY * 0.5;
              B.x += pushX * 0.5;
              B.y += pushY * 0.5;
            } else if (!A.fixed) {
              A.x -= pushX;
              A.y -= pushY;
            } else if (!B.fixed) {
              B.x += pushX;
              B.y += pushY;
            }
            moved = true;
          }
        }
      }
      if (!moved) break;
    }

    // 4. Compute tight balanced viewBox centered neatly around the layout
    let minX = -140, maxX = 140, minY = -120, maxY = 120;
    allItems.forEach(({ pos, pos: { radius } }) => {
      minX = Math.min(minX, pos.x - radius - 60);
      maxX = Math.max(maxX, pos.x + radius + 60);
      minY = Math.min(minY, pos.y - radius - 58);
      maxY = Math.max(maxY, pos.y + radius + 54);
    });
    const padX = 55;
    const padTop = 55;
    const padBottom = 80; // room for bottom "Agrandir" pill
    let vbX = minX - padX;
    let vbY = minY - padTop;
    let vbW = (maxX - minX) + padX * 2;
    let vbH = (maxY - minY) + padTop + padBottom;
    if (vbW < 760) {
      const diff = 760 - vbW;
      vbX -= diff / 2;
      vbW = 760;
    }
    if (vbH < 520) {
      const diff = 520 - vbH;
      vbY -= diff / 2;
      vbH = 520;
    }

    return { positions, links, allItems, viewBox: { x: vbX, y: vbY, w: vbW, h: vbH } };
  }

  function applyMapTransform() {
    const world = $('map-world');
    if (!world) return;
    const { tx, ty, scale } = state.mapView;
    world.setAttribute('transform', `translate(${tx.toFixed(2)} ${ty.toFixed(2)}) scale(${scale.toFixed(4)})`);
  }

  function resetMapView() {
    state.mapView = { scale: 1, tx: 0, ty: 0 };
    applyMapTransform();
  }

  function zoomMap(factor) {
    const next = Math.max(0.45, Math.min(3.2, state.mapView.scale * factor));
    const ratio = next / state.mapView.scale;
    state.mapView.scale = next;
    state.mapView.tx *= ratio;
    state.mapView.ty *= ratio;
    applyMapTransform();
  }

  function renderTopology() {
    renderTopologySvg();
    renderTopologyTree();
  }

  function renderTopologySvg() {
    const svg = $('topology-svg');
    const root = filterTopologyForMap(state.topology, state.mapFilter);
    if (!root) {
      svg.setAttribute('viewBox', '-380 -260 760 520');
      svg.innerHTML = `<text x="0" y="0" text-anchor="middle" fill="#94a3b8" font-size="14">Topologie en cours de chargement...</text>`;
      return;
    }

    const isLight = document.documentElement.getAttribute('data-theme') === 'light';
    const nodeBg = isLight ? '#ffffff' : '#172030';
    const textColor = isLight ? '#111827' : '#edf2f7';
    const mutedColor = isLight ? '#64748b' : '#94a3b8';
    const offlineStroke = isLight ? '#cbd5e1' : '#64748b';
    const offlineIcon = isLight ? '#9ca3af' : '#94a3b8';
    const activeIcon = isLight ? '#111827' : '#f1f5f9';
    const inactiveDot = isLight ? '#d1d5db' : '#334155';
    const inactiveOpacity = isLight ? 0.62 : 0.72;

    const layout = computeRadialLayout(root);
    state.mapBaseViewBox = layout.viewBox;
    const vb = layout.viewBox;
    svg.setAttribute('viewBox', `${vb.x.toFixed(1)} ${vb.y.toFixed(1)} ${vb.w.toFixed(1)} ${vb.h.toFixed(1)}`);

    const nodeLookup = new Map();
    layout.allItems.forEach((item) => nodeLookup.set(item.node.id, item.node));

    const defs = `
      <defs>
        <filter id="node-shadow" x="-30%" y="-30%" width="160%" height="160%">
          <feDropShadow dx="0" dy="2" stdDeviation="3" flood-color="#000000" flood-opacity="${isLight ? '0.12' : '0.45'}"/>
        </filter>
      </defs>
    `;

    // Draw radial links first (behind nodes)
    const lines = layout.links.map(({ parent, child }) => {
      const pPos = layout.positions.get(parent.id);
      const cPos = layout.positions.get(child.id);
      const isWifi = child.linkType !== 'eth';
      const stroke = child.active ? linkColor(child.linkType) : offlineStroke;
      const dash = isWifi ? 'stroke-dasharray="6 5"' : '';
      const width = child.role === 'repeater'
        ? (child.active ? 2.6 : 1.7)
        : (child.active ? 2.0 : 1.5);
      const opacity = child.active ? 0.92 : 0.65;
      return `<line class="topo-link" data-parent="${esc(parent.id)}" data-child="${esc(child.id)}" x1="${pPos.x.toFixed(1)}" y1="${pPos.y.toFixed(1)}" x2="${cPos.x.toFixed(1)}" y2="${cPos.y.toFixed(1)}" stroke="${stroke}" stroke-width="${width}" ${dash} stroke-linecap="round" opacity="${opacity}"/>`;
    });

    // Draw circular nodes
    const nodes = layout.allItems.map(({ node, pos }) => {
      const r = pos.radius;
      const isLivebox = node.role === 'livebox';
      const isRepeater = node.role === 'repeater';
      const isActive = isLivebox ? true : Boolean(node.active);
      const isUnknown = !isLivebox && !isRepeater && node.trust === 'unknown';

      const ringColor = isLivebox
        ? (isLight ? '#1f2937' : '#ff7900')
        : (isActive ? linkColor(node.linkType) : offlineStroke);
      const iconColor = isActive ? activeIcon : offlineIcon;
      const shortName = node.name.length > 18 ? node.name.slice(0, 17) + '…' : node.name;
      const rawSub = isLivebox
        ? (node.ipAddress || 'Passerelle')
        : ((node.note && node.note.trim()) ? node.note.trim() : (node.ipAddress || ''));
      const subLabel = rawSub.length > 20 ? rawSub.slice(0, 19) + '…' : rawSub;

      const nameY = subLabel ? -(r + 16) : -(r + 9);
      const subY = -(r + 6);

      // Signal quality & 4 signal dots below circle
      let footerSvg = '';
      if (!isLivebox) {
        const q = getSignalQuality(node);
        const labelY = r + 13;
        footerSvg += `<text class="topo-label-halo" x="0" y="${labelY}" text-anchor="middle" fill="${isActive ? mutedColor : offlineIcon}" font-size="8.8" font-weight="600">${esc(q.label)}</text>`;
        if (isActive && q.dots > 0) {
          const dotsY = r + 21;
          const dotOffsets = [-9.75, -3.25, 3.25, 9.75];
          footerSvg += dotOffsets.map((dx, idx) => {
            const fill = idx < q.dots ? q.color : inactiveDot;
            return `<circle cx="${dx}" cy="${dotsY}" r="2.1" fill="${fill}"/>`;
          }).join('');
        }
      }

      // Unknown warning badge on bottom-right rim
      const unknownBadge = isUnknown
        ? `
          <g transform="translate(${(r * 0.76).toFixed(1)}, ${(r * 0.64).toFixed(1)})">
            <circle cx="0" cy="0" r="7.5" fill="#f59e0b" stroke="${nodeBg}" stroke-width="1.8"/>
            <text x="0" y="3.3" text-anchor="middle" fill="#111827" font-size="9.5" font-weight="800">!</text>
          </g>
        `
        : '';

      const iconScale = isLivebox ? 1.05 : (isRepeater ? 1.0 : 0.92);

      return `
        <g class="topo-node" data-id="${esc(node.id)}" data-role="${esc(node.role)}" transform="translate(${pos.x.toFixed(1)}, ${pos.y.toFixed(1)})" opacity="${isActive ? 1 : inactiveOpacity}">
          <text class="topo-label-halo" x="0" y="${nameY}" text-anchor="middle" fill="${isActive ? textColor : offlineIcon}" font-size="${isLivebox ? '11.5' : '10.2'}" font-weight="700">${esc(shortName)}</text>
          ${subLabel ? `<text class="topo-label-halo" x="0" y="${subY}" text-anchor="middle" fill="${isActive ? mutedColor : offlineIcon}" font-size="8.3" font-weight="500">${esc(subLabel)}</text>` : ''}
          <circle class="topo-node-ring" cx="0" cy="0" r="${r}" fill="${nodeBg}" stroke="${ringColor}" stroke-width="${isLivebox ? 2.6 : (isRepeater ? 2.5 : 2.2)}" ${isActive ? 'filter="url(#node-shadow)"' : ''}/>
          <g transform="scale(${iconScale})">
            ${renderDeviceIconSvg(node, iconColor, isLight)}
          </g>
          ${unknownBadge}
          ${footerSvg}
        </g>
      `;
    });

    const { tx, ty, scale } = state.mapView;
    const emptyMsg = layout.allItems.length <= 1 && state.mapFilter !== 'all'
      ? `<text x="0" y="74" text-anchor="middle" fill="${mutedColor}" font-size="12">Aucun équipement ne correspond au filtre sélectionné.</text>`
      : '';

    svg.innerHTML = `
      ${defs}
      <g id="map-world" transform="translate(${tx.toFixed(2)} ${ty.toFixed(2)}) scale(${scale.toFixed(4)})">
        <g class="topo-links-layer">${lines.join('')}</g>
        <g class="topo-nodes-layer">${nodes.join('')}</g>
        ${emptyMsg}
      </g>
    `;

    const tooltip = $('map-tooltip');
    const viewport = $('map-viewport');

    svg.querySelectorAll('.topo-node').forEach((el) => {
      const id = el.dataset.id;
      const role = el.dataset.role;
      const node = nodeLookup.get(id);

      el.addEventListener('click', (e) => {
        if (state.mapDragMoved) return;
        e.stopPropagation();
        if (role === 'livebox') {
          openGlobalBandwidthGraph();
        } else if (id) {
          openDeviceGraphs(id);
        }
      });

      el.addEventListener('mouseenter', (e) => {
        if (!node) return;
        svg.querySelectorAll('.topo-link').forEach((ln) => {
          if (ln.dataset.child === id || ln.dataset.parent === id) {
            ln.classList.add('is-highlighted');
          }
        });
        showMapTooltip(node, e, viewport, tooltip);
      });

      el.addEventListener('mousemove', (e) => {
        if (!tooltip || tooltip.classList.contains('hidden')) return;
        positionMapTooltip(e, viewport, tooltip);
      });

      el.addEventListener('mouseleave', () => {
        svg.querySelectorAll('.topo-link.is-highlighted').forEach((ln) => ln.classList.remove('is-highlighted'));
        if (tooltip) tooltip.classList.add('hidden');
      });
    });
  }

  function showMapTooltip(node, event, viewport, tooltip) {
    if (!tooltip || !viewport) return;
    const q = getSignalQuality(node);
    const isLivebox = node.role === 'livebox';
    const trustHtml = isLivebox
      ? '<span class="pill pill-green" style="padding:1px 7px;font-size:10.5px;">Passerelle</span>'
      : (node.trust === 'known'
        ? '<span class="pill pill-green" style="padding:1px 7px;font-size:10.5px;">✓ Connu</span>'
        : '<span class="pill pill-amber" style="padding:1px 7px;font-size:10.5px;">⚠ Inconnu</span>');

    const rows = [];
    if (node.note) rows.push(`<div class="map-tooltip-row"><span>Note</span><strong>${esc(node.note)}</strong></div>`);
    if (node.ipAddress) rows.push(`<div class="map-tooltip-row"><span>IP</span><strong class="mono">${esc(node.ipAddress)}</strong></div>`);
    if (!isLivebox && node.id) rows.push(`<div class="map-tooltip-row"><span>MAC</span><strong class="mono">${esc(node.id)}</strong></div>`);
    if (node.vendor) rows.push(`<div class="map-tooltip-row"><span>Fabricant</span><strong>${esc(node.vendor)}</strong></div>`);
    if (!isLivebox) {
      const linkDesc = `${node.interfaceLabel || node.linkType || '—'}${node.rssi != null ? ` (${node.rssi} dBm)` : ''}`;
      rows.push(`<div class="map-tooltip-row"><span>Lien</span><strong>${esc(linkDesc)}</strong></div>`);
      rows.push(`<div class="map-tooltip-row"><span>Qualité</span><strong style="color:${q.color}">${esc(q.label)}</strong></div>`);
      if (node.active) {
        rows.push(`<div class="map-tooltip-row"><span>Débit</span><strong class="mono">↓ ${esc(formatRate(node.rxBytesPerSec))} · ↑ ${esc(formatRate(node.txBytesPerSec))}</strong></div>`);
      }
    }

    const hint = isLivebox
      ? 'Cliquer pour ouvrir la bande passante globale'
      : 'Cliquer pour ouvrir les graphes de cet équipement';

    tooltip.innerHTML = `
      <div class="map-tooltip-title">
        <span>${esc(node.name)}</span>
        ${trustHtml}
      </div>
      ${rows.join('')}
      <div class="map-tooltip-hint">${hint}</div>
    `;
    tooltip.classList.remove('hidden');
    positionMapTooltip(event, viewport, tooltip);
  }

  function positionMapTooltip(event, viewport, tooltip) {
    const rect = viewport.getBoundingClientRect();
    const tw = tooltip.offsetWidth || 220;
    const th = tooltip.offsetHeight || 120;
    let left = event.clientX - rect.left + 16;
    let top = event.clientY - rect.top - th / 2;
    if (left + tw > rect.width - 12) {
      left = event.clientX - rect.left - tw - 16;
    }
    left = Math.max(10, Math.min(rect.width - tw - 10, left));
    top = Math.max(10, Math.min(rect.height - th - 10, top));
    tooltip.style.left = `${left}px`;
    tooltip.style.top = `${top}px`;
  }

  function initMapControls() {
    const svg = $('topology-svg');
    const filterBtn = $('btn-map-filter');
    const filterMenu = $('map-filter-menu');
    const filterBadge = $('map-filter-active-label');
    const helpBtn = $('btn-map-help');
    const helpPop = $('map-help-popover');
    const mapCard = $('map-card');
    const expandBtn = $('btn-map-expand');
    const expandLabel = $('map-expand-label');

    if (!svg) return;

    // Filter popover toggle
    if (filterBtn && filterMenu) {
      filterBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        const open = filterMenu.classList.toggle('hidden') === false;
        filterBtn.setAttribute('aria-expanded', String(open));
        if (helpPop) {
          helpPop.classList.add('hidden');
          if (helpBtn) helpBtn.setAttribute('aria-expanded', 'false');
        }
      });

      filterMenu.querySelectorAll('.map-filter-item').forEach((item) => {
        item.addEventListener('click', (e) => {
          e.stopPropagation();
          const key = item.dataset.mapFilter || 'all';
          state.mapFilter = key;
          filterMenu.querySelectorAll('.map-filter-item').forEach((b) => b.classList.toggle('active', b === item));
          const lbl = MAP_FILTER_LABELS[key] || '';
          if (filterBadge) {
            filterBadge.textContent = lbl;
            filterBadge.classList.toggle('hidden', !lbl);
          }
          filterMenu.classList.add('hidden');
          filterBtn.setAttribute('aria-expanded', 'false');
          resetMapView();
          renderTopologySvg();
        });
      });
    }

    // Help popover toggle
    if (helpBtn && helpPop) {
      helpBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        const open = helpPop.classList.toggle('hidden') === false;
        helpBtn.setAttribute('aria-expanded', String(open));
        if (filterMenu) {
          filterMenu.classList.add('hidden');
          if (filterBtn) filterBtn.setAttribute('aria-expanded', 'false');
        }
      });
    }

    // Close popovers on outside click
    document.addEventListener('click', () => {
      if (filterMenu && !filterMenu.classList.contains('hidden')) {
        filterMenu.classList.add('hidden');
        if (filterBtn) filterBtn.setAttribute('aria-expanded', 'false');
      }
      if (helpPop && !helpPop.classList.contains('hidden')) {
        helpPop.classList.add('hidden');
        if (helpBtn) helpBtn.setAttribute('aria-expanded', 'false');
      }
    });

    // Bottom-right FAB actions
    const refreshBtn = $('btn-map-refresh');
    if (refreshBtn) refreshBtn.addEventListener('click', () => refreshLiveViews());
    const recenterBtn = $('btn-map-recenter');
    if (recenterBtn) recenterBtn.addEventListener('click', () => resetMapView());
    const zoomInBtn = $('btn-map-zoom-in');
    if (zoomInBtn) zoomInBtn.addEventListener('click', () => zoomMap(1.22));
    const zoomOutBtn = $('btn-map-zoom-out');
    if (zoomOutBtn) zoomOutBtn.addEventListener('click', () => zoomMap(1 / 1.22));

    // Bottom-center Agrandir / Réduire toggle
    function setExpanded(expanded) {
      state.mapExpanded = expanded;
      if (mapCard) mapCard.classList.toggle('is-expanded', expanded);
      if (expandLabel) expandLabel.textContent = expanded ? 'Réduire' : 'Agrandir';
      if (expandBtn) expandBtn.title = expanded ? 'Réduire la carte' : 'Agrandir la carte en plein écran';
    }
    if (expandBtn) {
      expandBtn.addEventListener('click', () => setExpanded(!state.mapExpanded));
    }
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && state.mapExpanded) {
        setExpanded(false);
      }
    });

    // Drag-to-pan on SVG canvas
    let dragging = false;
    let startX = 0;
    let startY = 0;
    let startTx = 0;
    let startTy = 0;

    svg.addEventListener('pointerdown', (e) => {
      if (e.button !== 0) return;
      dragging = true;
      state.mapDragMoved = false;
      startX = e.clientX;
      startY = e.clientY;
      startTx = state.mapView.tx;
      startTy = state.mapView.ty;
      svg.classList.add('is-dragging');
      if (svg.setPointerCapture) {
        try { svg.setPointerCapture(e.pointerId); } catch (_) {}
      }
    });

    svg.addEventListener('pointermove', (e) => {
      if (!dragging) return;
      const dxPx = e.clientX - startX;
      const dyPx = e.clientY - startY;
      if (Math.hypot(dxPx, dyPx) > 4) {
        state.mapDragMoved = true;
      }
      const rect = svg.getBoundingClientRect();
      const vb = state.mapBaseViewBox;
      const pxPerUnit = Math.min(rect.width / vb.w, rect.height / vb.h) || 1;
      state.mapView.tx = startTx + dxPx / pxPerUnit;
      state.mapView.ty = startTy + dyPx / pxPerUnit;
      applyMapTransform();
    });

    function endDrag(e) {
      if (!dragging) return;
      dragging = false;
      svg.classList.remove('is-dragging');
      if (svg.releasePointerCapture) {
        try { svg.releasePointerCapture(e.pointerId); } catch (_) {}
      }
      if (state.mapDragMoved) {
        setTimeout(() => { state.mapDragMoved = false; }, 60);
      }
    }
    svg.addEventListener('pointerup', endDrag);
    svg.addEventListener('pointercancel', endDrag);

    // Wheel zoom centered on cursor
    svg.addEventListener('wheel', (e) => {
      e.preventDefault();
      const factor = e.deltaY < 0 ? 1.12 : 1 / 1.12;
      const nextScale = Math.max(0.45, Math.min(3.2, state.mapView.scale * factor));
      const actualFactor = nextScale / state.mapView.scale;
      if (Math.abs(actualFactor - 1) < 1e-4) return;

      const rect = svg.getBoundingClientRect();
      const vb = state.mapBaseViewBox;
      const pxPerUnit = Math.min(rect.width / vb.w, rect.height / vb.h) || 1;
      const renderedW = vb.w * pxPerUnit;
      const renderedH = vb.h * pxPerUnit;
      const offX = (rect.width - renderedW) / 2;
      const offY = (rect.height - renderedH) / 2;
      const svgX = vb.x + (e.clientX - rect.left - offX) / pxPerUnit;
      const svgY = vb.y + (e.clientY - rect.top - offY) / pxPerUnit;

      state.mapView.tx = svgX - (svgX - state.mapView.tx) * actualFactor;
      state.mapView.ty = svgY - (svgY - state.mapView.ty) * actualFactor;
      state.mapView.scale = nextScale;
      applyMapTransform();
    }, { passive: false });
  }

  function renderTopologyTree() {
    const box = $('topology-tree');
    const root = filterTopologyWithIp(state.topology);
    if (!root) {
      box.innerHTML = '<div class="muted-sm">Chargement...</div>';
      return;
    }

    function renderBranch(node) {
      const icon = node.role === 'livebox' ? '🟠' : (node.role === 'repeater' ? '📡' : (node.linkType === 'eth' ? '🔌' : '📶'));
      const statusDot = `<span class="dot ${node.active ? 'dot-green' : 'dot-slate'}"></span>`;
      const trustPill = node.role === 'device'
        ? (node.trust === 'known'
            ? '<span class="pill pill-green">Connu</span>'
            : '<span class="pill pill-amber">Inconnu</span>')
        : '';
      const metaParts = [
        node.interfaceLabel,
        node.ipAddress,
        node.rssi != null ? `${node.rssi} dBm` : null,
        node.active && node.rxBytesPerSec > 0 ? `↓ ${formatRate(node.rxBytesPerSec)}` : null,
      ].filter(Boolean);

      const childrenHtml = (node.children || []).length > 0
        ? `<div class="tree-children">${node.children.map(renderBranch).join('')}</div>`
        : '';

      return `
        <div class="tree-node">
          <div class="tree-row" data-mac="${esc(node.id)}" data-role="${esc(node.role)}">
            <div class="tree-left">
              ${statusDot}
              <span>${icon}</span>
              <div>
                <div class="tree-name">${esc(node.name)}</div>
                <div class="tree-meta mono">${esc(metaParts.join(' · '))}</div>
              </div>
            </div>
            <div>${trustPill}</div>
          </div>
          ${childrenHtml}
        </div>
      `;
    }

    box.innerHTML = renderBranch(root);
    box.querySelectorAll('.tree-row').forEach((row) => {
      if (row.dataset.role !== 'livebox') {
        row.addEventListener('click', () => openDeviceGraphs(row.dataset.mac));
      }
    });
  }

  // ---------------- Devices Table ----------------
  function getFilteredDevices() {
    let list = state.devices.slice();
    switch (state.filter) {
      case 'active_ip':
        list = list.filter((d) => d.active && d.ipAddress && d.ipAddress.trim() !== '');
        break;
      case 'known':
        list = list.filter((d) => d.trust === 'known');
        break;
      case 'unknown':
        list = list.filter((d) => d.trust === 'unknown');
        break;
      case 'wifi':
        list = list.filter((d) => d.linkType !== 'eth');
        break;
      case 'eth':
        list = list.filter((d) => d.linkType === 'eth');
        break;
    }

    const q = state.search.trim().toLowerCase();
    if (q) {
      list = list.filter((d) =>
        (d.name || '').toLowerCase().includes(q) ||
        (d.mac || '').toLowerCase().includes(q) ||
        (d.ipAddress || '').toLowerCase().includes(q) ||
        (d.vendor || '').toLowerCase().includes(q) ||
        (d.note || '').toLowerCase().includes(q)
      );
    }

    list.sort((a, b) => {
      switch (state.sort) {
        case 'ip':
          return ipToNum(a.ipAddress) - ipToNum(b.ipAddress);
        case 'id':
          return (a.mac || '').localeCompare(b.mac || '');
        case 'bandwidth':
          return ((b.rxBytesPerSec || 0) + (b.txBytesPerSec || 0)) - ((a.rxBytesPerSec || 0) + (a.txBytesPerSec || 0));
        case 'trust':
          if (a.trust !== b.trust) return a.trust === 'unknown' ? -1 : 1;
          return (a.name || '').localeCompare(b.name || '');
        case 'name':
        default:
          return (a.name || '').localeCompare(b.name || '', 'fr', { sensitivity: 'base' });
      }
    });
    return list;
  }

  function renderDevicesTable() {
    const tbody = $('devices-tbody');
    const list = getFilteredDevices();
    if (list.length === 0) {
      tbody.innerHTML = '<tr><td colspan="7" class="muted" style="text-align:center;padding:24px;">Aucun équipement ne correspond aux filtres.</td></tr>';
      return;
    }

    tbody.innerHTML = list.map((d) => {
      const isKnown = d.trust === 'known';
      const muted = isDeviceEmailMuted(d.mac);
      return `
        <tr>
          <td>
            <span class="pill ${d.active ? 'pill-green' : 'pill-neutral'}">
              <span class="dot ${d.active ? 'dot-green' : 'dot-slate'}"></span>
              ${d.active ? 'Actif' : 'Hors ligne'}
            </span>
          </td>
          <td>
            <div class="dev-name-main">${esc(d.name)}</div>
            <div class="muted-sm">${esc(d.vendor || d.deviceType)}</div>
            ${d.note ? `<div class="dev-note">📝 ${esc(d.note)}</div>` : ''}
          </td>
          <td class="mono">
            <div>${esc(d.ipAddress || '—')}</div>
            <div class="muted-sm">${esc(d.mac)}</div>
          </td>
          <td>${linkBadge(d)}</td>
          <td class="mono">
            <div>↓ ${formatRate(d.rxBytesPerSec)}</div>
            <div class="muted-sm">↑ ${formatRate(d.txBytesPerSec)}</div>
          </td>
          <td>
            <button class="btn btn-sm ${isKnown ? 'btn-known' : 'btn-unknown'} js-toggle-trust" data-mac="${esc(d.mac)}" data-next="${isKnown ? 'unknown' : 'known'}">
              ${isKnown ? '✓ Connu' : '⚠ Inconnu'}
            </button>
          </td>
          <td>
            <div class="actions-cell">
              <button class="btn btn-sm btn-ghost js-open-graph" data-mac="${esc(d.mac)}">📈 Graphes</button>
              <button class="btn btn-sm ${muted ? 'btn-unknown' : 'btn-ghost'} js-toggle-email-mute" data-mac="${esc(d.mac)}" data-muted="${muted ? '1' : '0'}" title="${muted ? 'Alertes email d\'anomalie coupées — cliquer pour réactiver' : 'Couper les alertes email d\'anomalie pour cet équipement'}">
                ${muted ? '🔕 Mails coupés' : '🔔 Mails'}
              </button>
              <button class="btn btn-sm btn-ghost js-edit-note" data-mac="${esc(d.mac)}">📝 Note</button>
            </div>
          </td>
        </tr>
      `;
    }).join('');

    tbody.querySelectorAll('.js-toggle-trust').forEach((btn) => {
      btn.addEventListener('click', () => toggleTrust(btn.dataset.mac, btn.dataset.next));
    });
    tbody.querySelectorAll('.js-open-graph').forEach((btn) => {
      btn.addEventListener('click', () => openDeviceGraphs(btn.dataset.mac));
    });
    tbody.querySelectorAll('.js-toggle-email-mute').forEach((btn) => {
      btn.addEventListener('click', () => toggleDeviceEmailMute(btn.dataset.mac, btn.dataset.muted !== '1'));
    });
    tbody.querySelectorAll('.js-edit-note').forEach((btn) => {
      btn.addEventListener('click', () => editDeviceNote(btn.dataset.mac));
    });
  }

  async function toggleTrust(mac, nextTrust) {
    try {
      const res = await api(`/api/devices/${encodeURIComponent(mac)}/tag`, {
        method: 'PATCH',
        body: JSON.stringify({ trust: nextTrust }),
      });
      if (res.device) {
        upsertLocalDevice(res.device);
        toast(`${res.device.name} marqué comme ${nextTrust === 'known' ? 'CONNU' : 'INCONNU'}`);
      }
      await refreshOverviewAndTopology();
    } catch (e) {
      toast(`Erreur : ${e.message}`, true);
    }
  }

  async function editDeviceNote(mac) {
    const dev = state.devices.find((d) => d.mac === mac);
    if (!dev) return;
    const note = window.prompt(`Note pour ${dev.name} (${dev.mac}) :`, dev.note || '');
    if (note === null) return;
    try {
      const res = await api(`/api/devices/${encodeURIComponent(mac)}/tag`, {
        method: 'PATCH',
        body: JSON.stringify({ trust: dev.trust, note }),
      });
      if (res.device) {
        upsertLocalDevice(res.device);
        toast('Note enregistrée');
      }
    } catch (e) {
      toast(`Erreur : ${e.message}`, true);
    }
  }

  function upsertLocalDevice(updated) {
    const idx = state.devices.findIndex((d) => d.mac === updated.mac);
    if (idx >= 0) state.devices[idx] = updated;
    else state.devices.unshift(updated);
    renderDevicesTable();
    populateGraphDevicePicker();
    if (state.selectedMac === updated.mac && state.graphDetail) {
      state.graphDetail.device = updated;
      renderGraphMeta();
    }
  }

  // ---------------- Presence & Bandwidth Charts ----------------
  function formatRangeLabel(hours) {
    if (Number(hours) === 168) return '7j';
    return `${hours}h`;
  }

  function populateGraphDevicePicker() {
    const sel = $('graph-device-select');
    if (
      state.selectedMac !== ALL_DEVICES_KEY &&
      (!state.selectedMac || !state.devices.some((d) => d.mac === state.selectedMac))
    ) {
      const activeFirst = state.devices.find((d) => d.active) || state.devices[0];
      state.selectedMac = activeFirst ? activeFirst.mac : ALL_DEVICES_KEY;
    }
    const options = [
      `<option value="${ALL_DEVICES_KEY}" ${state.selectedMac === ALL_DEVICES_KEY ? 'selected' : ''}>🌐 Tous les équipements (bande passante globale)</option>`,
      ...state.devices.map(
        (d) => `<option value="${esc(d.mac)}" ${d.mac === state.selectedMac ? 'selected' : ''}>${d.active ? '🟢' : '⚪'} ${esc(d.name)} (${esc(d.ipAddress || d.mac)})</option>`
      ),
    ];
    sel.innerHTML = options.join('');
  }

  async function loadSelectedDeviceGraphs() {
    populateGraphDevicePicker();
    if (!state.selectedMac) return;
    const reqId = ++graphRequestSeq;
    const isGlobal = state.selectedMac === ALL_DEVICES_KEY;
    try {
      const endpoint = isGlobal
        ? `/api/bandwidth?hours=${state.graphHours}`
        : `/api/devices/${encodeURIComponent(state.selectedMac)}?hours=${state.graphHours}`;
      const detail = await api(endpoint);
      if (reqId !== graphRequestSeq) return;
      state.graphDetail = detail;
      renderGraphMeta();
      renderCharts();
    } catch (e) {
      if (reqId !== graphRequestSeq) return;
      toast(`Impossible de charger les graphes : ${e.message}`, true);
    }
  }

  function renderGraphMeta() {
    const detail = state.graphDetail;
    const isGlobal = state.selectedMac === ALL_DEVICES_KEY || detail?.scope === 'all';
    const presenceSection = $('presence-chart-section');
    const bwCanvasBox = $('bandwidth-canvas-box');
    const trustBtn = $('graph-toggle-trust');
    const bwTitle = $('bw-chart-title');
    const bwSubtitle = $('bw-chart-subtitle');

    if (isGlobal) {
      if (presenceSection) presenceSection.classList.add('hidden');
      if (bwCanvasBox) bwCanvasBox.classList.add('canvas-box-lg');
      if (trustBtn) trustBtn.classList.add('hidden');
      if (bwTitle) bwTitle.textContent = 'Graphe de bande passante — Tous les équipements';
      if (bwSubtitle) {
        bwSubtitle.textContent = 'Bande passante totale consommée par l\'ensemble des équipements : descendant (cyan) et montant (orange)';
      }
      if (!detail || detail.scope !== 'all') {
        $('graph-device-meta').innerHTML = '<span><strong>Périmètre :</strong> Ensemble des équipements · Chargement...</span>';
        return;
      }
      const rangeLbl = formatRangeLabel(detail.hours || state.graphHours);
      $('graph-device-meta').innerHTML = `
        <span><strong>Périmètre :</strong> Ensemble des équipements</span>
        <span><strong>Actifs (avec IP) :</strong> ${detail.activeDevices ?? 0} / ${detail.totalDevices ?? 0}</span>
        <span><strong>Équipements mesurés (${esc(rangeLbl)}) :</strong> ${detail.contributingDevices ?? 0}</span>
        <span><strong>Débit actuel ↓ :</strong> <code class="mono">${esc(formatRate(detail.currentRxBytesPerSec))} (${esc(formatBytesRate(detail.currentRxBytesPerSec))})</code></span>
        <span><strong>Débit actuel ↑ :</strong> <code class="mono">${esc(formatRate(detail.currentTxBytesPerSec))} (${esc(formatBytesRate(detail.currentTxBytesPerSec))})</code></span>
      `;
      return;
    }

    if (presenceSection) presenceSection.classList.remove('hidden');
    if (bwCanvasBox) bwCanvasBox.classList.remove('canvas-box-lg');
    if (trustBtn) trustBtn.classList.remove('hidden');
    if (bwTitle) bwTitle.textContent = 'Graphe de bande passante';
    if (bwSubtitle) {
      bwSubtitle.textContent = 'Débit descendant (cyan) et montant (orange) par équipement';
    }

    if (!detail || !detail.device) return;
    const d = detail.device;
    const isKnown = d.trust === 'known';

    trustBtn.className = `btn btn-sm ${isKnown ? 'btn-known' : 'btn-unknown'}`;
    trustBtn.textContent = isKnown ? '✓ Connu (cliquer pour Inconnu)' : '⚠ Inconnu (marquer Connu)';
    trustBtn.onclick = () => toggleTrust(d.mac, isKnown ? 'unknown' : 'known');

    $('graph-device-meta').innerHTML = `
      <span><strong>MAC :</strong> <code class="mono">${esc(d.mac)}</code></span>
      <span><strong>IP :</strong> <code class="mono">${esc(d.ipAddress || '—')}</code></span>
      <span><strong>Lien :</strong> ${esc(d.interfaceName || d.linkType)}${d.rssi != null ? ` (${d.rssi} dBm)` : ''}</span>
      <span><strong>Première vue :</strong> ${esc(formatDateTime(d.firstSeenMs))}</span>
      <span><strong>Dernière activité :</strong> ${esc(formatDateTime(d.lastSeenMs))}</span>
    `;
    $('presence-uptime-badge').textContent = `Disponibilité (${formatRangeLabel(detail.hours)}) : ${(detail.uptimePercent || 0).toFixed(1)} %`;
  }

  function renderCharts() {
    if (!state.graphDetail) return;
    const isGlobal = state.selectedMac === ALL_DEVICES_KEY || state.graphDetail.scope === 'all';
    if (!isGlobal) {
      drawPresenceChart(state.graphDetail.presence || []);
    }
    drawBandwidthChart(state.graphDetail.bandwidth || []);
  }

  function prepCanvas(canvas) {
    const rect = canvas.parentElement.getBoundingClientRect();
    const dpr = window.devicePixelRatio || 1;
    const w = Math.max(300, rect.width - 16);
    const h = Math.max(80, rect.height - 16);
    canvas.width = w * dpr;
    canvas.height = h * dpr;
    const ctx = canvas.getContext('2d');
    ctx.scale(dpr, dpr);
    return { ctx, w, h };
  }

  function drawPresenceChart(spans) {
    const canvas = $('presence-canvas');
    const tooltip = $('presence-tooltip');
    const { ctx, w, h } = prepCanvas(canvas);
    ctx.clearRect(0, 0, w, h);

    const muted = getComputedStyle(document.documentElement).getPropertyValue('--muted').trim() || '#94a3b8';
    if (!spans.length) {
      ctx.fillStyle = muted;
      ctx.font = '13px sans-serif';
      ctx.fillText('Aucune donnée de présence sur cette période.', 16, h / 2);
      return;
    }

    const padL = 12, padR = 12, padT = 14, barH = h - 44;
    const minTs = spans[0].startMs;
    const maxTs = spans[spans.length - 1].endMs;
    const spanMs = Math.max(1, maxTs - minTs);
    const plotW = w - padL - padR;

    spans.forEach((s) => {
      const x1 = padL + ((s.startMs - minTs) / spanMs) * plotW;
      const x2 = padL + ((s.endMs - minTs) / spanMs) * plotW;
      ctx.fillStyle = s.online ? '#22c55e' : '#334155';
      ctx.fillRect(x1, padT, Math.max(1.5, x2 - x1), barH);
    });

    // Time ticks
    ctx.fillStyle = muted;
    ctx.font = '11px monospace';
    const ticks = 5;
    for (let i = 0; i <= ticks; i++) {
      const ts = minTs + (spanMs * i) / ticks;
      const x = padL + (plotW * i) / ticks;
      const lbl = formatDateTime(ts);
      const align = i === 0 ? 'left' : (i === ticks ? 'right' : 'center');
      ctx.textAlign = align;
      ctx.fillText(lbl, x, h - 8);
    }

    canvas.onmousemove = (e) => {
      const r = canvas.getBoundingClientRect();
      const mx = e.clientX - r.left;
      const ratio = (mx - padL) / plotW;
      if (ratio < 0 || ratio > 1) { tooltip.classList.add('hidden'); return; }
      const ts = minTs + ratio * spanMs;
      const hit = spans.find((s) => ts >= s.startMs && ts <= s.endMs);
      if (!hit) { tooltip.classList.add('hidden'); return; }
      const mins = Math.max(1, Math.round((hit.endMs - hit.startMs) / 60000));
      tooltip.textContent = `${hit.online ? '🟢 En ligne' : '⚪ Hors ligne'} · ${formatDateTime(hit.startMs)} → ${formatDateTime(hit.endMs)} (${mins} min)`;
      tooltip.style.left = Math.min(r.width - 260, Math.max(8, mx + 10)) + 'px';
      tooltip.style.top = '8px';
      tooltip.classList.remove('hidden');
    };
    canvas.onmouseleave = () => tooltip.classList.add('hidden');
  }

  function drawBandwidthChart(points) {
    const canvas = $('bandwidth-canvas');
    const tooltip = $('bandwidth-tooltip');
    const { ctx, w, h } = prepCanvas(canvas);
    ctx.clearRect(0, 0, w, h);

    const muted = getComputedStyle(document.documentElement).getPropertyValue('--muted').trim() || '#94a3b8';
    const border = getComputedStyle(document.documentElement).getPropertyValue('--border').trim() || '#263145';

    if (!points.length) {
      $('bw-summary-stats').textContent = 'En attente d\'échantillons...';
      ctx.fillStyle = muted;
      ctx.font = '13px sans-serif';
      ctx.fillText('Aucun échantillon de bande passante sur cette période.', 16, h / 2);
      return;
    }

    const maxRx = Math.max(...points.map((p) => p.rxBytesPerSec || 0), 0);
    const maxTx = Math.max(...points.map((p) => p.txBytesPerSec || 0), 0);
    const avgRx = points.reduce((s, p) => s + (p.rxBytesPerSec || 0), 0) / points.length;
    const avgTx = points.reduce((s, p) => s + (p.txBytesPerSec || 0), 0) / points.length;
    $('bw-summary-stats').innerHTML = `
      <span style="color:#06b6d4">↓ Pic ${formatRate(maxRx)} · Moy ${formatRate(avgRx)}</span>
      <span style="color:#ff7900">↑ Pic ${formatRate(maxTx)} · Moy ${formatRate(avgTx)}</span>
    `;

    const padL = 74, padR = 16, padT = 16, padB = 30;
    const plotW = w - padL - padR;
    const plotH = h - padT - padB;
    const maxVal = Math.max(maxRx, maxTx, 1024) * 1.15;
    const minTs = points[0].timestampMs;
    const maxTs = Math.max(points[points.length - 1].timestampMs, minTs + 1000);
    const spanMs = maxTs - minTs;

    const xOf = (ts) => padL + ((ts - minTs) / spanMs) * plotW;
    const yOf = (val) => padT + plotH - (val / maxVal) * plotH;

    // Horizontal gridlines
    ctx.strokeStyle = border;
    ctx.fillStyle = muted;
    ctx.font = '11px monospace';
    ctx.textAlign = 'right';
    for (let i = 0; i <= 4; i++) {
      const val = (maxVal * i) / 4;
      const y = yOf(val);
      ctx.beginPath();
      ctx.moveTo(padL, y);
      ctx.lineTo(padL + plotW, y);
      ctx.stroke();
      ctx.fillText(formatRate(val), padL - 8, y + 4);
    }

    // Time axis
    ctx.textAlign = 'center';
    for (let i = 0; i <= 4; i++) {
      const ts = minTs + (spanMs * i) / 4;
      const x = xOf(ts);
      ctx.fillText(formatDateTime(ts), x, h - 8);
    }

    function drawSeries(key, strokeColor, fillColor) {
      if (points.length === 1) {
        const x = padL + plotW / 2;
        const y = yOf(points[0][key] || 0);
        ctx.beginPath();
        ctx.arc(x, y, 5, 0, Math.PI * 2);
        ctx.fillStyle = strokeColor;
        ctx.fill();
        return;
      }
      ctx.beginPath();
      points.forEach((pt, idx) => {
        const x = xOf(pt.timestampMs);
        const y = yOf(pt[key] || 0);
        if (idx === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      });
      ctx.strokeStyle = strokeColor;
      ctx.lineWidth = 2;
      ctx.stroke();

      // Fill under curve
      ctx.lineTo(xOf(points[points.length - 1].timestampMs), padT + plotH);
      ctx.lineTo(xOf(points[0].timestampMs), padT + plotH);
      ctx.closePath();
      ctx.fillStyle = fillColor;
      ctx.fill();
    }

    drawSeries('rxBytesPerSec', '#06b6d4', 'rgba(6, 182, 212, 0.16)');
    drawSeries('txBytesPerSec', '#ff7900', 'rgba(255, 121, 0, 0.14)');

    canvas.onmousemove = (e) => {
      const r = canvas.getBoundingClientRect();
      const mx = e.clientX - r.left;
      const ratio = (mx - padL) / plotW;
      if (ratio < 0 || ratio > 1) { tooltip.classList.add('hidden'); return; }
      const targetTs = minTs + ratio * spanMs;
      let nearest = points[0];
      let best = Math.abs(points[0].timestampMs - targetTs);
      for (const pt of points) {
        const d = Math.abs(pt.timestampMs - targetTs);
        if (d < best) { best = d; nearest = pt; }
      }
      tooltip.innerHTML = `<strong>${formatDateTime(nearest.timestampMs)}</strong><br/>↓ ${formatRate(nearest.rxBytesPerSec)} (${formatBytesRate(nearest.rxBytesPerSec)})<br/>↑ ${formatRate(nearest.txBytesPerSec)} (${formatBytesRate(nearest.txBytesPerSec)})`;
      tooltip.style.left = Math.min(r.width - 220, Math.max(padL, mx + 12)) + 'px';
      tooltip.style.top = '12px';
      tooltip.classList.remove('hidden');
    };
    canvas.onmouseleave = () => tooltip.classList.add('hidden');
  }

  // ---------------- Per-Device Email Mute Helpers ----------------
  function isDeviceEmailMuted(mac) {
    const norm = String(mac || '').trim().toUpperCase();
    if (!norm) return false;
    const list = state.anomalyConfig?.emailMutedMacs || [];
    return list.some((m) => String(m || '').trim().toUpperCase() === norm);
  }

  async function toggleDeviceEmailMute(mac, muted) {
    const norm = String(mac || '').trim().toUpperCase();
    if (!norm) return;
    try {
      const res = await api('/api/anomalies/mute', {
        method: 'POST',
        body: JSON.stringify({ mac: norm, muted: !!muted }),
      });
      if (res.config) {
        state.anomalyConfig = res.config;
      }
      const dev = state.devices.find((d) => String(d.mac || '').toUpperCase() === norm);
      const label = dev ? `${dev.name} (${norm})` : norm;
      toast(
        muted
          ? `🔕 Alertes email coupées pour ${label} (détection conservée dans l'onglet Anomalies)`
          : `🔔 Alertes email réactivées pour ${label}`,
      );
      renderDevicesTable();
      renderAnomaliesTable();
      renderEmailMutedConfigUi();
    } catch (err) {
      toast(`Erreur : ${err.message}`, true);
    }
  }

  function renderEmailMutedConfigUi() {
    const selectEl = $('cfg-anom-mute-select');
    const chipsEl = $('cfg-anom-email-muted-chips');
    const inputEl = $('cfg-anom-email-muted');
    const mutedList = (state.anomalyConfig?.emailMutedMacs || [])
      .map((m) => String(m || '').trim().toUpperCase())
      .filter(Boolean);

    if (inputEl) {
      inputEl.value = mutedList.join(', ');
    }

    if (selectEl) {
      const candidates = [...state.devices]
        .filter((d) => !mutedList.includes(String(d.mac || '').toUpperCase()))
        .sort((a, b) => (a.name || '').localeCompare(b.name || ''));
      if (!candidates.length) {
        selectEl.innerHTML = '<option value="">Tous les équipements sont déjà exclus des emails</option>';
      } else {
        selectEl.innerHTML = [
          '<option value="">— Choisir un équipement à exclure des emails —</option>',
          ...candidates.map(
            (d) => `<option value="${esc(d.mac)}">${esc(d.name)} (${esc(d.mac)})</option>`,
          ),
        ].join('');
      }
    }

    if (chipsEl) {
      if (!mutedList.length) {
        chipsEl.innerHTML = '<span class="muted-sm">Aucun équipement exclu des alertes email.</span>';
      } else {
        chipsEl.innerHTML = mutedList.map((mac) => {
          const dev = state.devices.find((d) => String(d.mac || '').toUpperCase() === mac);
          const label = dev ? `${dev.name} (${mac})` : mac;
          return `
            <span class="muted-chip">
              🔕 ${esc(label)}
              <button type="button" class="muted-chip-remove js-unmute-chip" data-mac="${esc(mac)}" title="Réactiver les alertes email pour ${esc(label)}">✕</button>
            </span>
          `;
        }).join('');

        chipsEl.querySelectorAll('.js-unmute-chip').forEach((btn) => {
          btn.addEventListener('click', () => toggleDeviceEmailMute(btn.dataset.mac, false));
        });
      }
    }
  }

  // ---------------- Anomalies Table ----------------
  async function loadAnomalies({ silent = false } = {}) {
    try {
      const res = await api('/api/anomalies?limit=200');
      state.anomalies = res.anomalies || [];
      if (res.config) {
        state.anomalyConfig = res.config;
      }
      renderAnomaliesTable();
      renderDevicesTable();
    } catch (e) {
      if (!silent) {
        toast(`Erreur anomalies : ${e.message}`, true);
      }
    }
  }

  function renderAnomaliesTable() {
    const tbody = $('anomalies-tbody');
    if (!tbody) return;
    const q = state.anomalySearch.trim().toLowerCase();
    const list = state.anomalies.filter((a) => {
      if (state.anomalyFilter === 'unacked' && a.acknowledged) return false;
      if (!q) return true;
      return (a.deviceName || '').toLowerCase().includes(q) ||
        (a.deviceMac || '').toLowerCase().includes(q) ||
        (a.typeLabel || a.type || '').toLowerCase().includes(q) ||
        (a.title || '').toLowerCase().includes(q) ||
        (a.description || '').toLowerCase().includes(q);
    });

    if (!list.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="muted" style="text-align:center;padding:24px;">Aucune anomalie détectée pour ce filtre.</td></tr>';
      return;
    }

    tbody.innerHTML = list.map((a, idx) => {
      const sevCls = a.severity === 'critical' ? 'pill-red'
        : a.severity === 'warning' ? 'pill-amber'
        : 'pill-cyan';
      const muted = isDeviceEmailMuted(a.deviceMac);
      const mailBadge = a.emailSent
        ? '<span class="pill pill-green">✉️ Envoyé</span>'
        : muted
          ? '<span class="pill pill-amber">🔕 Mails coupés</span>'
          : '<span class="pill pill-neutral">—</span>';
      const metricTags = Object.entries(a.metrics || {})
        .slice(0, 4)
        .map(([k, v]) => `<span class="metric-tag mono">${esc(k)}: ${esc(v)}</span>`)
        .join('');
      return `
        <tr class="${a.acknowledged ? 'row-acked' : ''}">
          <td class="mono">${esc(formatDateTime(a.timestampMs))}</td>
          <td><span class="pill ${sevCls}">${esc(a.severityLabel || a.severity)}</span></td>
          <td>
            <div class="dev-name-main">${esc(a.deviceName)}</div>
            <div class="muted-sm mono">${esc(a.deviceMac)}</div>
          </td>
          <td>
            <div class="anomaly-title">${esc(a.title)}</div>
            <div class="anomaly-desc">${esc(a.description)}</div>
            ${metricTags ? `<div class="metrics-inline">${metricTags}</div>` : ''}
          </td>
          <td>${mailBadge}</td>
          <td>
            <div class="btn-group">
              ${!a.acknowledged ? `<button class="btn btn-sm btn-accent js-ack-anom" data-id="${a.id}">✓ Acquitter</button>` : '<span class="muted-sm">Acquittée</span>'}
              <button class="btn btn-sm ${muted ? 'btn-unknown' : 'btn-ghost'} js-anom-mute" data-mac="${esc(a.deviceMac)}" data-muted="${muted ? '1' : '0'}" title="${muted ? 'Réactiver les emails d\'anomalie pour cet équipement' : 'Couper les emails d\'anomalie pour cet équipement (détection conservée)'}">
                ${muted ? '🔔 Réactiver mails' : '🔕 Couper mails'}
              </button>
              <button class="btn btn-sm btn-ghost js-anom-graph" data-mac="${esc(a.deviceMac)}">📈</button>
              <button class="btn btn-sm btn-ghost js-anom-json" data-idx="${idx}">JSON</button>
            </div>
          </td>
        </tr>
      `;
    }).join('');

    tbody.querySelectorAll('.js-ack-anom').forEach((btn) => {
      btn.addEventListener('click', async () => {
        const id = Number(btn.dataset.id);
        try {
          await api('/api/anomalies/ack', {
            method: 'POST',
            body: JSON.stringify({ id }),
          });
          const item = state.anomalies.find((x) => x.id === id);
          if (item) item.acknowledged = true;
          renderAnomaliesTable();
          refreshOverviewAndTopology();
        } catch (err) {
          toast(`Erreur : ${err.message}`, true);
        }
      });
    });

    tbody.querySelectorAll('.js-anom-mute').forEach((btn) => {
      btn.addEventListener('click', () => toggleDeviceEmailMute(btn.dataset.mac, btn.dataset.muted !== '1'));
    });

    tbody.querySelectorAll('.js-anom-graph').forEach((btn) => {
      btn.addEventListener('click', () => openDeviceGraphs(btn.dataset.mac));
    });

    tbody.querySelectorAll('.js-anom-json').forEach((btn) => {
      btn.addEventListener('click', () => {
        const a = list[Number(btn.dataset.idx)];
        showModal(`Anomalie : ${a.typeLabel || a.type} (${a.deviceMac})`, `<pre class="modal-pre">${esc(JSON.stringify(a, null, 2))}</pre>`);
      });
    });
  }

  // ---------------- Events Table ----------------
  async function loadEvents({ silent = false } = {}) {
    try {
      const res = await api('/api/events?limit=150');
      state.events = res.events || [];
      renderEventsTable();
    } catch (e) {
      if (!silent) {
        toast(`Erreur événements : ${e.message}`, true);
      }
    }
  }

  function renderEventsTable() {
    const tbody = $('events-tbody');
    const q = state.eventSearch.trim().toLowerCase();
    const list = state.events.filter((ev) => {
      if (!q) return true;
      return (ev.deviceName || '').toLowerCase().includes(q) ||
        (ev.deviceMac || '').toLowerCase().includes(q) ||
        (ev.reason || '').toLowerCase().includes(q) ||
        (ev.summary || '').toLowerCase().includes(q);
    });

    if (!list.length) {
      tbody.innerHTML = '<tr><td colspan="5" class="muted" style="text-align:center;padding:24px;">Aucun événement enregistré.</td></tr>';
      return;
    }

    tbody.innerHTML = list.map((ev, idx) => {
      const reasonCls = ev.reason === 'anomaly' ? 'pill-red'
        : ev.reason === 'new_device' ? 'pill-amber'
        : ev.reason === 'email_sent' ? 'pill-green'
        : ev.reason === 'email_error' ? 'pill-red'
        : 'pill-neutral';
      return `
        <tr>
          <td class="mono">${esc(formatTime(ev.timestampMs))}</td>
          <td><span class="pill ${reasonCls}">${esc(ev.reason)}</span></td>
          <td>
            <div class="dev-name-main">${esc(ev.deviceName)}</div>
            <div class="muted-sm mono">${esc(ev.deviceMac)}</div>
          </td>
          <td>${esc(ev.summary)}</td>
          <td><button class="btn btn-sm btn-ghost js-show-raw" data-idx="${idx}">JSON</button></td>
        </tr>
      `;
    }).join('');

    tbody.querySelectorAll('.js-show-raw').forEach((btn) => {
      btn.addEventListener('click', () => {
        const ev = list[Number(btn.dataset.idx)];
        let pretty = ev.rawJson || '{}';
        try { pretty = JSON.stringify(JSON.parse(pretty), null, 2); } catch (_) {}
        showModal(`Événement : ${ev.reason} (${ev.deviceMac})`, `<pre class="modal-pre">${esc(pretty)}</pre>`);
      });
    });
  }

  // ---------------- Config Forms ----------------
  async function loadConfig() {
    try {
      const [lb, smtp, anom] = await Promise.all([
        api('/api/config/livebox'),
        api('/api/config/smtp'),
        api('/api/config/anomalies'),
      ]);
      const lc = lb.config || {};
      $('cfg-lb-url').value = lc.url || 'http://livebox.home/';
      $('cfg-lb-user').value = lc.username || 'admin';
      $('cfg-lb-pass').value = '';
      $('cfg-lb-demo').checked = !!lc.demoMode;
      $('cfg-lb-pass-hint').textContent = lc.hasPassword
        ? '✓ Un mot de passe chiffré est enregistré dans le coffre.'
        : 'Aucun mot de passe enregistré pour l\'instant.';
      $('vault-badge').textContent = `🔒 ${lb.vault?.algorithm || 'AES-256-GCM'} (${lb.vault?.keySource || 'vault'})`;

      const sc = smtp.config || {};
      $('cfg-smtp-enabled').checked = !!sc.enabled;
      $('cfg-smtp-host').value = sc.host || '';
      $('cfg-smtp-port').value = sc.port || 587;
      $('cfg-smtp-user').value = sc.username || '';
      $('cfg-smtp-pass').value = '';
      $('cfg-smtp-pass').placeholder = sc.hasPassword ? '•••••••• (enregistré — laisser vide pour conserver)' : 'Mot de passe SMTP';
      $('cfg-smtp-from').value = sc.fromAddress || '';
      $('cfg-smtp-to').value = sc.toAddresses || '';
      $('cfg-smtp-ssl').checked = !!sc.useSsl;
      $('cfg-smtp-insecure').checked = !!sc.allowInsecure;

      const ac = anom.config || {};
      state.anomalyConfig = ac;
      if ($('cfg-anom-enabled')) {
        $('cfg-anom-enabled').checked = ac.enabled !== false;
        $('cfg-anom-email').checked = ac.emailEnabled !== false;
        $('cfg-anom-cooldown').value = ac.emailCooldownMinutes ?? 120;
        $('cfg-anom-sensitivity').value = ac.sensitivity || 'medium';
        $('cfg-anom-learning').value = ac.learningHours ?? 24;
        $('cfg-anom-debounce').value = ac.microCutDebounceSeconds ?? 20;
        $('cfg-anom-flapping').value = ac.flappingMinTransitions ?? 8;
        $('cfg-anom-dormant').value = ac.dormantDays ?? 14;
        $('cfg-anom-excluded').value = Array.isArray(ac.excludedMacs) ? ac.excludedMacs.join(', ') : '';
        renderEmailMutedConfigUi();
      }
    } catch (e) {
      toast(`Erreur config : ${e.message}`, true);
    }
  }

  function initConfigForms() {
    $('livebox-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const msg = $('cfg-lb-msg');
      msg.textContent = 'Enregistrement...';
      try {
        await api('/api/config/livebox', {
          method: 'POST',
          body: JSON.stringify({
            url: $('cfg-lb-url').value,
            username: $('cfg-lb-user').value,
            password: $('cfg-lb-pass').value || undefined,
            demoMode: $('cfg-lb-demo').checked,
          }),
        });
        $('cfg-lb-pass').value = '';
        msg.textContent = '✓ Enregistré et chiffré !';
        msg.className = 'form-msg text-green';
        await loadAll();
      } catch (err) {
        msg.textContent = `✗ ${err.message}`;
        msg.className = 'form-msg text-red';
      }
    });

    $('smtp-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const msg = $('cfg-smtp-msg');
      msg.textContent = 'Enregistrement...';
      try {
        await api('/api/config/smtp', {
          method: 'POST',
          body: JSON.stringify(readSmtpFormPayload()),
        });
        $('cfg-smtp-pass').value = '';
        msg.textContent = '✓ Configuration SMTP chiffrée et enregistrée !';
        msg.className = 'form-msg text-green';
      } catch (err) {
        msg.textContent = `✗ ${err.message}`;
        msg.className = 'form-msg text-red';
      }
    });

    $('btn-smtp-test').addEventListener('click', async () => {
      const msg = $('cfg-smtp-msg');
      msg.textContent = 'Envoi du mail de test...';
      try {
        const res = await api('/api/config/smtp_test', {
          method: 'POST',
          body: JSON.stringify(readSmtpFormPayload()),
        });
        msg.textContent = `✓ ${res.message || 'Email envoyé !'}`;
        msg.className = 'form-msg text-green';
        toast('Email de test envoyé avec succès !');
      } catch (err) {
        msg.textContent = `✗ ${err.message}`;
        msg.className = 'form-msg text-red';
      }
    });

    if ($('btn-anom-mute-add')) {
      $('btn-anom-mute-add').addEventListener('click', async () => {
        const mac = $('cfg-anom-mute-select')?.value;
        if (!mac) {
          toast('Sélectionnez d\'abord un équipement dans la liste.', true);
          return;
        }
        await toggleDeviceEmailMute(mac, true);
      });
    }

    if ($('anomaly-form')) {
      $('anomaly-form').addEventListener('submit', async (e) => {
        e.preventDefault();
        const msg = $('cfg-anom-msg');
        msg.textContent = 'Enregistrement...';
        try {
          const res = await api('/api/config/anomalies', {
            method: 'POST',
            body: JSON.stringify({
              enabled: $('cfg-anom-enabled').checked,
              emailEnabled: $('cfg-anom-email').checked,
              emailCooldownMinutes: Number($('cfg-anom-cooldown').value) || 120,
              sensitivity: $('cfg-anom-sensitivity').value || 'medium',
              learningHours: Number($('cfg-anom-learning').value) ?? 24,
              microCutDebounceSeconds: Number($('cfg-anom-debounce').value) ?? 20,
              flappingMinTransitions: Number($('cfg-anom-flapping').value) || 8,
              dormantDays: Number($('cfg-anom-dormant').value) || 14,
              excludedMacs: $('cfg-anom-excluded').value,
              emailMutedMacs: $('cfg-anom-email-muted') ? $('cfg-anom-email-muted').value : [],
            }),
          });
          if (res.config) {
            state.anomalyConfig = res.config;
            renderEmailMutedConfigUi();
            renderDevicesTable();
            renderAnomaliesTable();
          }
          msg.textContent = '✓ Paramètres de détection enregistrés !';
          msg.className = 'form-msg text-green';
        } catch (err) {
          msg.textContent = `✗ ${err.message}`;
          msg.className = 'form-msg text-red';
        }
      });
    }

    if ($('btn-test-anomaly')) {
      $('btn-test-anomaly').addEventListener('click', async () => {
        const msg = $('cfg-anom-msg');
        msg.textContent = 'Déclenchement d\'une anomalie test...';
        try {
          const res = await api('/api/demo/anomaly', { method: 'POST', body: '{}' });
          const sent = res.anomaly?.emailSent;
          msg.textContent = sent
            ? '✓ Anomalie créée et email d\'alerte envoyé !'
            : '✓ Anomalie créée (email non envoyé : SMTP inactif ou cooldown actif).';
          msg.className = 'form-msg text-green';
        } catch (err) {
          msg.textContent = `✗ ${err.message}`;
          msg.className = 'form-msg text-red';
        }
      });
    }
  }

  function readSmtpFormPayload() {
    return {
      enabled: $('cfg-smtp-enabled').checked,
      host: $('cfg-smtp-host').value,
      port: Number($('cfg-smtp-port').value) || 587,
      useSsl: $('cfg-smtp-ssl').checked,
      allowInsecure: $('cfg-smtp-insecure').checked,
      username: $('cfg-smtp-user').value,
      password: $('cfg-smtp-pass').value || undefined,
      fromAddress: $('cfg-smtp-from').value,
      toAddresses: $('cfg-smtp-to').value,
    };
  }

  // ---------------- Modal ----------------
  function showModal(title, html) {
    $('modal-title').textContent = title;
    $('modal-body').innerHTML = html;
    $('modal-backdrop').classList.remove('hidden');
  }

  // ---------------- SSE Real-Time Stream ----------------
  function connectSse() {
    if (state.sse) state.sse.close();
    const badge = $('sse-badge');
    const es = new EventSource(`${BASE_PATH}/api/stream`);
    state.sse = es;
    let sseHasOpened = false;

    es.onopen = () => {
      badge.className = 'pill pill-green';
      badge.innerHTML = '<span class="dot dot-green"></span> Flux temps réel';
      if (sseHasOpened) {
        // Reconnected after a drop / proxy timeout: catch up missed events & state
        loadEvents({ silent: true });
        refreshLiveViews();
      }
      sseHasOpened = true;
    };

    es.onerror = () => {
      badge.className = 'pill pill-amber';
      badge.innerHTML = '<span class="dot dot-amber"></span> Reconnexion flux...';
    };

    es.addEventListener('overview', (e) => {
      state.overview = JSON.parse(e.data);
      renderOverview();
    });

    es.addEventListener('reload', () => {
      if (state.selectedMac !== ALL_DEVICES_KEY) {
        state.selectedMac = null;
      }
      state.graphDetail = null;
      loadAll();
    });

    es.addEventListener('status', () => loadAll());

    es.addEventListener('device_update', (e) => {
      upsertLocalDevice(JSON.parse(e.data));
      refreshOverviewAndTopology();
    });

    es.addEventListener('new_device', (e) => {
      const payload = JSON.parse(e.data);
      toast(`🚨 ${payload.message || 'Nouvel équipement inconnu détecté !'}`, true);
      loadAll();
    });

    es.addEventListener('anomaly', (e) => {
      const anom = JSON.parse(e.data);
      if (anom.id != null && !state.anomalies.some((a) => a.id === anom.id)) {
        state.anomalies.unshift(anom);
        if (state.anomalies.length > 250) state.anomalies.pop();
      }
      renderAnomaliesTable();
      toast(`🛡️ [${anom.severityLabel || anom.severity}] ${anom.title || 'Anomalie détectée'}`, true);
    });

    es.addEventListener('event', (e) => {
      const ev = JSON.parse(e.data);
      if (ev.id != null && state.events.some((existing) => existing.id === ev.id)) {
        return;
      }
      state.events.unshift(ev);
      if (state.events.length > 250) state.events.pop();
      renderEventsTable();
    });

    es.addEventListener('topology', (e) => {
      state.topology = JSON.parse(e.data);
      renderTopology();
      updateAutoRefreshBadge();
    });

    es.addEventListener('tick', () => {
      // Lightweight periodic refresh of rates, overview & visual map
      refreshLiveViews();
    });

    es.addEventListener('bandwidth', (e) => {
      const b = JSON.parse(e.data);
      const dev = state.devices.find((d) => d.mac === b.mac);
      if (dev) {
        dev.rxBytesPerSec = b.rxBytesPerSec;
        dev.txBytesPerSec = b.txBytesPerSec;
        renderDevicesTable();
        if (state.overview && state.overview.stats) {
          const activeWithIp = state.devices.filter((d) => d.active && d.ipAddress && d.ipAddress.trim() !== '');
          state.overview.stats.totalRxBytesPerSec = activeWithIp.reduce((sum, d) => sum + (Number(d.rxBytesPerSec) || 0), 0);
          state.overview.stats.totalTxBytesPerSec = activeWithIp.reduce((sum, d) => sum + (Number(d.txBytesPerSec) || 0), 0);
          renderOverview();
        }
      }
      scheduleTopologyRefresh();
    });
  }

  let topoDebounceTimer = null;
  function scheduleTopologyRefresh() {
    if (topoDebounceTimer) return;
    topoDebounceTimer = setTimeout(() => {
      topoDebounceTimer = null;
      refreshOverviewAndTopology();
    }, 1500);
  }

  function updateAutoRefreshBadge() {
    const badge = $('topo-autorefresh-badge');
    if (badge) {
      badge.textContent = `↻ Auto 10s · ${formatTime(Date.now())}`;
    }
  }

  async function refreshLiveViews() {
    try {
      const [ov, devs, topo] = await Promise.all([
        api('/api/overview'),
        api('/api/devices'),
        api('/api/topology'),
      ]);
      state.overview = ov;
      state.devices = devs.devices || [];
      state.topology = topo.topology;
      renderOverview();
      renderTopology();
      renderDevicesTable();
      updateAutoRefreshBadge();
      if (document.getElementById('tab-graphs').classList.contains('active')) {
        loadSelectedDeviceGraphs();
      }
      if (document.getElementById('tab-anomalies')?.classList.contains('active')) {
        loadAnomalies({ silent: true });
      }
      if (document.getElementById('tab-events').classList.contains('active')) {
        loadEvents({ silent: true });
      }
    } catch (_) {}
  }

  async function refreshOverviewAndTopology() {
    try {
      const [ov, topo] = await Promise.all([api('/api/overview'), api('/api/topology')]);
      state.overview = ov;
      state.topology = topo.topology;
      renderOverview();
      renderTopology();
      updateAutoRefreshBadge();
    } catch (_) {}
  }

  async function loadAll() {
    try {
      const [ov, devs, topo, evs, anoms] = await Promise.all([
        api('/api/overview'),
        api('/api/devices'),
        api('/api/topology'),
        api('/api/events?limit=150'),
        api('/api/anomalies?limit=200'),
      ]);
      state.overview = ov;
      state.devices = devs.devices || [];
      state.topology = topo.topology;
      state.events = evs.events || [];
      state.anomalies = anoms.anomalies || [];
      if (anoms.config) {
        state.anomalyConfig = anoms.config;
      }
      renderOverview();
      renderTopology();
      renderDevicesTable();
      populateGraphDevicePicker();
      renderAnomaliesTable();
      renderEventsTable();
      updateAutoRefreshBadge();
      if (document.getElementById('tab-graphs').classList.contains('active')) {
        loadSelectedDeviceGraphs();
      }
    } catch (e) {
      toast(`Erreur de chargement : ${e.message}`, true);
    }
  }

  // ---------------- Boot ----------------
  function init() {
    initTheme();
    initMapControls();
    initConfigForms();

    document.querySelectorAll('.tab').forEach((btn) => {
      btn.addEventListener('click', () => switchTab(btn.dataset.tab));
    });

    const bwKpiBtn = $('btn-kpi-bandwidth-graph');
    if (bwKpiBtn) {
      bwKpiBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        openGlobalBandwidthGraph();
      });
    }

    const bwKpiCard = $('kpi-card-bandwidth');
    if (bwKpiCard) {
      bwKpiCard.addEventListener('click', openGlobalBandwidthGraph);
      bwKpiCard.addEventListener('keydown', (e) => {
        if (e.key === 'Enter' || e.key === ' ') {
          e.preventDefault();
          openGlobalBandwidthGraph();
        }
      });
    }

    $('device-filters').querySelectorAll('.chip').forEach((chip) => {
      chip.addEventListener('click', () => {
        $('device-filters').querySelectorAll('.chip').forEach((c) => c.classList.remove('active'));
        chip.classList.add('active');
        state.filter = chip.dataset.filter;
        renderDevicesTable();
      });
    });

    $('device-search').addEventListener('input', (e) => {
      state.search = e.target.value;
      renderDevicesTable();
    });

    $('device-sort').addEventListener('change', (e) => {
      state.sort = e.target.value;
      renderDevicesTable();
    });

    $('graph-device-select').addEventListener('change', (e) => {
      state.selectedMac = e.target.value;
      state.graphDetail = null;
      renderGraphMeta();
      loadSelectedDeviceGraphs();
    });

    $('graph-range-chips').querySelectorAll('.chip').forEach((chip) => {
      chip.addEventListener('click', () => {
        $('graph-range-chips').querySelectorAll('.chip').forEach((c) => c.classList.remove('active'));
        chip.classList.add('active');
        state.graphHours = Number(chip.dataset.hours) || 24;
        loadSelectedDeviceGraphs();
      });
    });

    if ($('anomaly-filters')) {
      $('anomaly-filters').querySelectorAll('.chip').forEach((chip) => {
        chip.addEventListener('click', () => {
          $('anomaly-filters').querySelectorAll('.chip').forEach((c) => c.classList.remove('active'));
          chip.classList.add('active');
          state.anomalyFilter = chip.dataset.filter;
          renderAnomaliesTable();
        });
      });
    }

    if ($('anomaly-search')) {
      $('anomaly-search').addEventListener('input', (e) => {
        state.anomalySearch = e.target.value;
        renderAnomaliesTable();
      });
    }

    if ($('btn-refresh-anomalies')) {
      $('btn-refresh-anomalies').addEventListener('click', loadAnomalies);
    }

    if ($('btn-ack-all-anomalies')) {
      $('btn-ack-all-anomalies').addEventListener('click', async () => {
        try {
          await api('/api/anomalies/ack', {
            method: 'POST',
            body: JSON.stringify({ all: true }),
          });
          state.anomalies.forEach((a) => { a.acknowledged = true; });
          renderAnomaliesTable();
          refreshOverviewAndTopology();
          toast('Toutes les anomalies ont été acquittées.');
        } catch (err) {
          toast(`Erreur : ${err.message}`, true);
        }
      });
    }

    $('event-search').addEventListener('input', (e) => {
      state.eventSearch = e.target.value;
      renderEventsTable();
    });

    $('btn-refresh-events').addEventListener('click', loadEvents);
    $('btn-refresh-topo').addEventListener('click', refreshLiveViews);

    $('btn-sim-device').addEventListener('click', async () => {
      try {
        await api('/api/demo/new_device', { method: 'POST' });
      } catch (e) {
        toast(`Erreur simulation : ${e.message}`, true);
      }
    });

    if ($('btn-sim-anomaly')) {
      $('btn-sim-anomaly').addEventListener('click', async () => {
        try {
          await api('/api/demo/anomaly', { method: 'POST', body: '{}' });
        } catch (e) {
          toast(`Erreur simulation anomalie : ${e.message}`, true);
        }
      });
    }

    $('modal-close').addEventListener('click', () => $('modal-backdrop').classList.add('hidden'));
    $('modal-backdrop').addEventListener('click', (e) => {
      if (e.target === $('modal-backdrop')) $('modal-backdrop').classList.add('hidden');
    });

    window.addEventListener('resize', () => {
      if (state.graphDetail && document.getElementById('tab-graphs').classList.contains('active')) {
        renderCharts();
      }
    });

    loadAll();
    connectSse();

    // Automatic periodic refresh every 10s (pauses when browser tab is hidden)
    setInterval(() => {
      if (!document.hidden) {
        refreshLiveViews();
      }
    }, 10000);
  }

  document.addEventListener('DOMContentLoaded', init);
})();
