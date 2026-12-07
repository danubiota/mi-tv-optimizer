const state = {
  adbReady: false,
  subnets: [],
  devices: [],
  catalog: null,
  apps: [],
  activeSerial: null,
  activeDeviceName: "",
  snapshot: null,
  backups: [],
  busy: false
};

// Utility: escape HTML to prevent XSS
function esc(str) {
  if (str === null || str === undefined) return "";
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

function addLog(status, msg) {
  const box = document.getElementById("logBox");
  const now = new Date().toLocaleTimeString("pt-BR");
  const cls = status === "ok" ? "log-ok" : status === "error" ? "log-error" : status === "skipped" ? "log-skipped" : "log-info";
  const tag = status === "ok" ? "[OK]" : status === "error" ? "[ERRO]" : status === "skipped" ? "[AVISO]" : "[INFO]";
  const div = document.createElement("div");
  div.className = "log-line";
  div.innerHTML = `<span class="log-tag ${cls}">${tag}</span><span>[${now}] ${esc(msg)}</span>`;
  box.appendChild(div);
  box.scrollTop = box.scrollHeight;
}

function clearLogs() {
  document.getElementById("logBox").innerHTML = "";
}

function showBanner(type, text) {
  const el = document.getElementById("globalAlert");
  el.className = `alert alert-${type}`;
  el.textContent = text;
  el.classList.remove("hidden");
}

function hideBanner() {
  document.getElementById("globalAlert").classList.add("hidden");
}

async function api(path, body = null) {
  const opts = body !== null
    ? { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }
    : { method: "GET" };
  const res = await fetch(path, opts);
  const data = await res.json();
  return { status: res.status, data };
}

function openGuideModal() {
  document.getElementById("guideModal").classList.add("open");
}

function closeGuideModal() {
  document.getElementById("guideModal").classList.remove("open");
}

function switchTab(tabId) {
  document.querySelectorAll(".tab-btn").forEach(b => b.classList.toggle("active", b.dataset.tab === tabId));
  document.querySelectorAll(".tab-pane").forEach(p => p.classList.toggle("active", p.id === "tab-" + tabId));
}

async function init() {
  try {
    const [stRes, catRes] = await Promise.all([api("/api/status"), api("/api/catalog")]);
    if (stRes.data.ok) {
      updateStatusUI(stRes.data);
    }
    if (catRes.data.ok) {
      state.catalog = catRes.data.packages;
      state.apps = catRes.data.apps || [];
    }
  } catch (err) {
    showBanner("err", "Erro ao inicializar o painel local: " + err.message);
  }
}

function updateStatusUI(data) {
  state.adbReady = Boolean(data.adbReady);
  state.subnets = data.subnets || [];
  state.devices = data.devices || [];

  const pill = document.getElementById("adbStatusPill");
  const txt = document.getElementById("adbStatusText");
  const btn = document.getElementById("btnInstallAdb");

  if (state.adbReady) {
    pill.className = "pill ok";
    txt.textContent = data.adbVersion ? data.adbVersion : "ADB Pronto";
    btn.classList.add("hidden");
  } else {
    pill.className = "pill warn";
    txt.textContent = "ADB não instalado";
    btn.classList.remove("hidden");
  }

  const scanInput = document.getElementById("scanPrefix");
  if (!scanInput.value && state.subnets.length > 0) {
    scanInput.placeholder = `Auto (${state.subnets[0].prefix}.x)`;
  }

  renderDeviceList();
}

async function installAdb() {
  const btn = document.getElementById("btnInstallAdb");
  btn.disabled = true;
  btn.textContent = "Baixando ADB oficial...";
  addLog("info", "Baixando platform-tools oficial do Google (dl.google.com)...");
  showBanner("info", "Baixando e extraindo o ADB oficial do Google... aguarde alguns segundos.");
  try {
    const { data } = await api("/api/adb/install", {});
    if (data.ok) {
      addLog("ok", "ADB oficial instalado em: " + data.adbPath);
      showBanner("ok", "ADB oficial do Google instalado e pronto para uso!");
      const st = await api("/api/status");
      if (st.data.ok) updateStatusUI(st.data);
    } else {
      addLog("error", data.error || "Falha ao baixar ADB.");
      showBanner("err", data.error || "Falha ao baixar ADB.");
    }
  } catch (e) {
    addLog("error", "Erro de rede ao baixar ADB: " + e.message);
    showBanner("err", "Erro ao baixar ADB: " + e.message);
  } finally {
    btn.disabled = false;
    btn.textContent = "Instalar ADB Oficial (Google)";
  }
}

async function scanNetwork() {
  const btn = document.getElementById("btnScan");
  const prefix = document.getElementById("scanPrefix").value.trim();
  btn.disabled = true;
  btn.textContent = "Buscando...";
  addLog("info", `Escaneando rede local na porta 5555${prefix ? " (" + prefix + ".x)" : " (sub-redes ativas)"}...`);
  try {
    const { data } = await api("/api/network/scan", { prefix, port: 5555 });
    const container = document.getElementById("scanResults");
    container.innerHTML = "";
    if (!data.ok) {
      addLog("error", data.error || "Falha no scanner.");
      return;
    }
    const hosts = data.hosts || [];
    if (hosts.length === 0) {
      container.innerHTML = `<p class="muted">Nenhum aparelho com porta 5555 aberta foi encontrado em ${(data.scannedPrefixes || []).join(", ")}. Verifique se a Depuração ADB está ativa na TV ou informe o IP manualmente.</p>`;
      addLog("skipped", "Scanner finalizado: nenhum aparelho com porta 5555 aberta encontrado.");
    } else {
      addLog("ok", `Scanner encontrou ${hosts.length} aparelho(s) com ADB ativo na rede!`);
      hosts.forEach(h => {
        const div = document.createElement("div");
        div.className = "scan-host";
        div.innerHTML = `
          <span><strong>${esc(h.ip)}</strong>:${h.port}</span>
          <button class="btn btn-sm btn-primary" onclick="quickAddDiscovered('${esc(h.ip)}', ${h.port})">Conectar</button>
        `;
        container.appendChild(div);
      });
    }
  } catch (e) {
    addLog("error", "Erro no scanner: " + e.message);
  } finally {
    btn.disabled = false;
    btn.textContent = "Escanear";
  }
}

async function quickAddDiscovered(ip, port) {
  const existing = state.devices.find(d => d.ip === ip && Number(d.port) === Number(port));
  const name = existing ? existing.name : `Android TV (${ip})`;
  await api("/api/devices/save", { name, ip, port });
  const st = await api("/api/status");
  if (st.data.ok) updateStatusUI(st.data);
  await connectDevice(ip, port, name);
}

async function addAndConnectManual() {
  const name = document.getElementById("devName").value.trim();
  const ip = document.getElementById("devIp").value.trim();
  const port = parseInt(document.getElementById("devPort").value.trim() || "5555", 10);
  if (!ip) {
    showBanner("warn", "Informe o endereço IP da Mi Box ou Mi Stick.");
    return;
  }
  const finalName = name || `Android TV (${ip})`;
  const res = await api("/api/devices/save", { name: finalName, ip, port });
  if (res.data.ok) {
    state.devices = res.data.devices || [];
    renderDeviceList();
    document.getElementById("devName").value = "";
    document.getElementById("devIp").value = "";
    await connectDevice(ip, port, finalName);
  }
}

async function deleteDevice(id) {
  const res = await api("/api/devices/delete", { id });
  if (res.data.ok) {
    state.devices = res.data.devices || [];
    if (state.activeSerial === id) {
      state.activeSerial = null;
      state.snapshot = null;
      document.getElementById("deviceWorkspace").classList.add("hidden");
      document.getElementById("emptyPanel").classList.remove("hidden");
    }
    renderDeviceList();
  }
}

function renderDeviceList() {
  const list = document.getElementById("deviceList");
  document.getElementById("savedCountBadge").textContent = state.devices.length;
  if (state.devices.length === 0) {
    list.innerHTML = `<p class="muted">Nenhum aparelho salvo ainda. Escaneie sua rede ou adicione o IP de uma Mi Box / Mi Stick.</p>`;
    return;
  }
  list.innerHTML = "";
  state.devices.forEach(dev => {
    const serial = `${dev.ip}:${dev.port}`;
    const isActive = state.activeSerial === serial;
    const item = document.createElement("div");
    item.className = `device-item ${isActive ? "active" : ""}`;
    const meta = dev.lastFriendlyModel
      ? `${dev.lastFriendlyModel}${dev.lastAndroid ? " • Android " + dev.lastAndroid : ""}`
      : "Ainda não inspecionado";
    item.innerHTML = `
      <div class="device-item-head">
        <div>
          <div class="device-name">${esc(dev.name)}</div>
          <div class="device-sub">${esc(serial)}</div>
        </div>
        ${isActive ? '<span class="badge green">Conectado</span>' : ''}
      </div>
      <div class="device-meta">${esc(meta)}</div>
      <div class="row">
        <button class="btn btn-sm ${isActive ? 'btn-success' : 'btn-primary'}" style="flex:1;" onclick="connectDevice('${esc(dev.ip)}', ${dev.port}, '${esc(dev.name)}')">
          ${isActive ? 'Re-inspecionar' : 'Conectar'}
        </button>
        <button class="btn btn-sm btn-danger" onclick="deleteDevice('${esc(dev.id)}')">Remover</button>
      </div>
    `;
    list.appendChild(item);
  });
}

async function connectDevice(ip, port, name) {
  if (!state.adbReady) {
    showBanner("warn", "Instale o ADB oficial primeiro clicando no botão laranja no topo da página.");
    return;
  }
  hideBanner();
  addLog("info", `Conectando via ADB em ${ip}:${port} (${name})...`);
  showBanner("info", `Conectando em ${name} (${ip}:${port})...`);

  try {
    const { data } = await api("/api/device/connect", { ip, port });
    if (!data.ok) {
      if (data.state === "unauthorized") {
        showBanner("warn", data.message);
        addLog("skipped", data.message);
      } else {
        showBanner("err", data.message || "Não foi possível conectar.");
        addLog("error", data.message || "Falha na conexão ADB.");
      }
      return;
    }

    state.activeSerial = data.serial;
    state.activeDeviceName = name;
    addLog("ok", data.message);
    await inspectActiveDevice();
  } catch (e) {
    showBanner("err", "Erro ao conectar: " + e.message);
    addLog("error", e.message);
  }
}

async function inspectActiveDevice() {
  if (!state.activeSerial) return;
  addLog("info", `Lendo modelo, versão do Android, pacotes e configurações de ${state.activeSerial}...`);
  try {
    const { data } = await api("/api/device/inspect", { serial: state.activeSerial });
    if (!data.ok) {
      showBanner("err", data.error || "Falha ao inspecionar aparelho.");
      addLog("error", data.error || "Falha ao inspecionar.");
      return;
    }
    state.snapshot = data.snapshot;
    state.backups = data.backups || [];
    if (data.devices) state.devices = data.devices;
    hideBanner();
    addLog("ok", `Inspeção concluída: ${state.snapshot.friendlyModel} (Android ${state.snapshot.androidVersion}, SDK ${state.snapshot.sdk}) — ${state.snapshot.installedPackages.length} pacotes encontrados.`);
    renderDeviceList();
    renderWorkspace();
  } catch (e) {
    showBanner("err", "Erro na inspeção: " + e.message);
    addLog("error", e.message);
  }
}

function renderWorkspace() {
  const snap = state.snapshot;
  if (!snap) return;

  document.getElementById("emptyPanel").classList.add("hidden");
  document.getElementById("deviceWorkspace").classList.remove("hidden");

  document.getElementById("heroTitle").textContent = `${state.activeDeviceName} — ${snap.friendlyModel}`;
  document.getElementById("heroAndroidBadge").textContent = `Android ${snap.androidVersion || "?"} (SDK ${snap.sdk})`;
  document.getElementById("heroSerialBadge").textContent = snap.serial;
  document.getElementById("heroSub").textContent = `Modelo interno: ${snap.model || "-"} • Codinome: ${snap.deviceCode || "-"} • Arquitetura: ${snap.abiList || "-"}`;

  document.getElementById("statRam").textContent = snap.memTotalMb
    ? `${snap.memAvailMb} MB livre / ${snap.memTotalMb} MB`
    : "Indisponível";
  document.getElementById("statStorage").textContent = snap.storageText || "Indisponível";

  const animVal = snap.settings.window_animation_scale || "1.0";
  document.getElementById("statAnim").textContent = `${animVal}x`;

  const dnsMode = snap.settings.private_dns_mode;
  const dnsSpec = snap.settings.private_dns_specifier;
  if (!snap.supportsPrivateDns) {
    document.getElementById("statDns").textContent = "Indisponível (Android < 9)";
  } else if (dnsMode === "hostname" && dnsSpec) {
    document.getElementById("statDns").textContent = dnsSpec;
  } else {
    document.getElementById("statDns").textContent = "Padrão (Sem bloqueio)";
  }

  document.getElementById("statDisabled").textContent = `${snap.disabledPackages.length} desativados`;

  // Auto-adjust DNS option compatibility
  const dnsCheck = document.getElementById("optDnsEnabled");
  const dnsHostInput = document.getElementById("optDnsHost");
  const dnsNote = document.getElementById("dnsCompatNote");
  if (!snap.supportsPrivateDns) {
    dnsCheck.checked = false;
    dnsCheck.disabled = true;
    dnsHostInput.disabled = true;
    dnsNote.innerHTML = `<span style="color:#fcd34d;">Este aparelho roda Android ${esc(snap.androidVersion)} (SDK ${snap.sdk}). DNS Privado exige Android 9+. Será ignorado automaticamente.</span>`;
  } else {
    dnsCheck.disabled = false;
    dnsHostInput.disabled = false;
    dnsNote.innerHTML = `<span style="color:#86efac;">Compatível (Android ${esc(snap.androidVersion)}).</span> Bloqueia domínios de anúncios e telemetria no sistema.`;
  }

  // Recommend 3 background processes for 1 GB RAM devices (Mi Stick)
  const maxCachedSelect = document.getElementById("optMaxCached");
  if (snap.memTotalMb > 0 && snap.memTotalMb <= 1200) {
    maxCachedSelect.value = "3";
  }

  renderDebloatCategories();
  renderAppsAndLauncher();
  renderAllPackages();
  renderBackups();
  updateApplySummary();
}

function renderDebloatCategories() {
  const container = document.getElementById("debloatCategories");
  container.innerHTML = "";
  const snap = state.snapshot;
  const installedSet = new Set(snap.installedPackages);
  const disabledSet = new Set(snap.disabledPackages);

  let totalPresent = 0;

  (state.catalog.categories || []).forEach(cat => {
    const presentPkgs = cat.packages.filter(p => installedSet.has(p.id));
    if (presentPkgs.length === 0) return;
    totalPresent += presentPkgs.length;

    const activeCount = presentPkgs.filter(p => !disabledSet.has(p.id)).length;
    const block = document.createElement("div");
    block.className = "cat-block";
    block.innerHTML = `
      <div class="cat-header">
        <div>
          <h3>${esc(cat.title)}</h3>
          <p>${esc(cat.description)}</p>
        </div>
        <div class="row-wrap">
          <span class="badge ${cat.risk === 'optional' ? 'amber' : 'blue'}">${presentPkgs.length} encontrado(s) • ${activeCount} ativo(s)</span>
        </div>
      </div>
      <div class="pkg-list">
        ${presentPkgs.map(p => {
          const alreadyDisabled = disabledSet.has(p.id);
          const checked = !alreadyDisabled && cat.defaultSelected;
          return `
            <label class="pkg-row ${alreadyDisabled ? 'disabled-already' : ''}">
              <input type="checkbox" class="debloat-chk" data-pkg="${esc(p.id)}" data-default="${cat.defaultSelected ? '1' : '0'}"
                ${checked ? 'checked' : ''} ${alreadyDisabled ? 'disabled' : ''} onchange="updateApplySummary()" />
              <div>
                <div class="pkg-name">
                  <span>${esc(p.name)}</span>
                  ${alreadyDisabled ? '<span class="badge green">Já desativado</span>' : '<span class="badge">Ativo</span>'}
                </div>
                <div class="pkg-id">${esc(p.id)}</div>
                <div class="pkg-desc">${esc(p.desc)}</div>
              </div>
            </label>
          `;
        }).join("")}
      </div>
    `;
    container.appendChild(block);
  });

  if (totalPresent === 0) {
    container.innerHTML = `<div class="alert alert-ok">Nenhum pacote de bloatware conhecido foi encontrado ativo neste aparelho! Você ainda pode usar as otimizações extras abaixo ou conferir a aba "Todos os Pacotes".</div>`;
  }
}

function selectRecommendedDebloat() {
  document.querySelectorAll(".debloat-chk:not(:disabled)").forEach(chk => {
    chk.checked = chk.dataset.default === "1";
  });
  updateApplySummary();
}

function clearDebloatSelection() {
  document.querySelectorAll(".debloat-chk:not(:disabled)").forEach(chk => {
    chk.checked = false;
  });
  updateApplySummary();
}

function updateApplySummary() {
  const selectedCount = document.querySelectorAll(".debloat-chk:checked").length;
  const parts = [];
  if (selectedCount > 0) parts.push(`${selectedCount} pacote(s) para desativar`);
  if (document.getElementById("optAnimEnabled").checked) parts.push("animações");
  if (document.getElementById("optDnsEnabled").checked && !document.getElementById("optDnsEnabled").disabled) parts.push("DNS Privado");
  if (document.getElementById("optTrimCaches").checked) parts.push("limpeza de cache");
  if (document.getElementById("optLimitBg").checked) parts.push("limite em 2º plano");

  const el = document.getElementById("applySummary");
  el.textContent = parts.length > 0
    ? "Será aplicado (com backup automático antes): " + parts.join(" + ") + "."
    : "Selecione ao menos um pacote ou otimização acima.";
}

async function applyOptimizations() {
  if (!state.activeSerial || state.busy) return;
  const pkgs = Array.from(document.querySelectorAll(".debloat-chk:checked")).map(c => c.dataset.pkg);

  const payload = {
    serial: state.activeSerial,
    disablePackages: pkgs,
    animations: {
      enabled: document.getElementById("optAnimEnabled").checked,
      scale: document.getElementById("optAnimScale").value
    },
    privateDns: {
      enabled: document.getElementById("optDnsEnabled").checked && !document.getElementById("optDnsEnabled").disabled,
      hostname: document.getElementById("optDnsHost").value.trim() || "dns.adguard-dns.com"
    },
    memoryPrivacy: {
      trimCaches: document.getElementById("optTrimCaches").checked,
      disableTelemetry: document.getElementById("optDisableTelemetry").checked,
      limitBackground: document.getElementById("optLimitBg").checked,
      maxCachedProcesses: parseInt(document.getElementById("optMaxCached").value, 10)
    }
  };

  const btn = document.getElementById("btnApplyAll");
  state.busy = true;
  btn.disabled = true;
  btn.textContent = "Aplicando otimizações...";
  addLog("info", `Iniciando otimização segura em ${state.activeSerial} (${pkgs.length} pacotes selecionados)...`);

  try {
    const { data } = await api("/api/device/apply", payload);
    if (!data.ok) {
      showBanner("err", data.error || "Falha ao aplicar otimizações.");
      addLog("error", data.error || "Erro desconhecido.");
      return;
    }
    (data.logs || []).forEach(l => addLog(l.status, l.message));
    state.snapshot = data.snapshot;
    state.backups = data.backups || [];
    renderWorkspace();
    showBanner("ok", `Otimização concluída com sucesso! Backup salvo (${data.backupId}). Recomenda-se reiniciar a TV se desejar sentir o ganho total de RAM.`);
  } catch (e) {
    showBanner("err", "Erro ao aplicar: " + e.message);
    addLog("error", e.message);
  } finally {
    state.busy = false;
    btn.disabled = false;
    btn.textContent = "Salvar Backup e Aplicar Otimizações";
  }
}

function renderAppsAndLauncher() {
  const snap = state.snapshot;
  const installedSet = new Set(snap.installedPackages);
  const enabledSet = new Set(snap.enabledPackages);
  const grid = document.getElementById("appsGrid");
  grid.innerHTML = "";

  const installedAltLaunchers = [];

  state.apps.forEach(app => {
    const altIds = app.altPackageNames || [];
    const isInstalled = installedSet.has(app.packageName) || altIds.some(id => installedSet.has(id));
    const isEnabled = enabledSet.has(app.packageName);

    if (app.role === "launcher" && isEnabled) {
      installedAltLaunchers.push(app);
    }

    const card = document.createElement("div");
    card.className = "app-card";
    card.innerHTML = `
      <div>
        <div class="row-wrap" style="justify-content: space-between; margin-bottom: 6px;">
          <strong>${esc(app.name)}</strong>
          ${isInstalled ? '<span class="badge green">Instalado</span>' : '<span class="badge">Não instalado</span>'}
        </div>
        <p class="muted">${esc(app.description)}</p>
        <div class="pkg-id mt-8">${esc(app.packageName)}</div>
      </div>
      <div class="row-wrap" style="justify-content: space-between;">
        <a href="${esc(app.homepage)}" target="_blank" rel="noopener" class="muted" style="text-decoration: underline;">Repositório oficial</a>
        <button class="btn btn-sm btn-primary" onclick="installOfficialApp('${esc(app.id)}', this)">
          ${isInstalled ? 'Atualizar via ADB' : 'Baixar & Instalar via ADB'}
        </button>
      </div>
    `;
    grid.appendChild(card);
  });

  // Launcher Manager state
  const stockLaunchers = state.catalog.stockLaunchers || [];
  const activeStock = stockLaunchers.filter(s => enabledSet.has(s));
  const stockBadge = document.getElementById("stockLauncherBadge");
  if (activeStock.length > 0) {
    stockBadge.className = "badge amber";
    stockBadge.textContent = "Launcher padrão: ATIVO (" + activeStock.join(", ") + ")";
  } else {
    stockBadge.className = "badge green";
    stockBadge.textContent = "Launcher padrão: DESATIVADO";
  }

  const sel = document.getElementById("altLauncherSelect");
  sel.innerHTML = "";
  const btnDis = document.getElementById("btnActivateLauncher");
  const btnKeep = document.getElementById("btnActivateLauncherKeep");

  if (installedAltLaunchers.length === 0) {
    const opt = document.createElement("option");
    opt.textContent = "Instale Projectivy ou FLauncher acima primeiro";
    opt.value = "";
    sel.appendChild(opt);
    btnDis.disabled = true;
    btnKeep.disabled = true;
  } else {
    installedAltLaunchers.forEach(l => {
      const opt = document.createElement("option");
      opt.value = l.id;
      opt.textContent = l.name;
      sel.appendChild(opt);
    });
    btnDis.disabled = false;
    btnKeep.disabled = false;
  }
}

async function installOfficialApp(appId, btnEl) {
  if (!state.activeSerial) return;
  const oldTxt = btnEl.textContent;
  btnEl.disabled = true;
  btnEl.textContent = "Baixando e instalando...";
  addLog("info", `Buscando release oficial e instalando ${appId} em ${state.activeSerial}...`);

  try {
    const { data } = await api("/api/device/app/install", { serial: state.activeSerial, appId });
    if (data.ok) {
      addLog("ok", `${data.message} (arquivo: ${data.fileName})`);
      showBanner("ok", data.message);
      state.snapshot = data.snapshot;
      renderWorkspace();
    } else {
      addLog("error", data.error || data.message || "Falha ao instalar aplicativo.");
      showBanner("err", data.error || data.message || "Falha ao instalar aplicativo.");
    }
  } catch (e) {
    addLog("error", "Erro ao instalar app: " + e.message);
    showBanner("err", e.message);
  } finally {
    btnEl.disabled = false;
    btnEl.textContent = oldTxt;
  }
}

async function activateAltLauncher(disableStock) {
  const appId = document.getElementById("altLauncherSelect").value;
  const app = state.apps.find(a => a.id === appId);
  if (!app) return;

  addLog("info", `Ativando ${app.name}${disableStock ? " e desativando o launcher padrão com trava de segurança" : ""}...`);
  try {
    const { data } = await api("/api/device/launcher/switch", {
      serial: state.activeSerial,
      action: "enable_alt",
      targetPackage: app.packageName,
      homeActivity: app.homeActivity,
      disableStock
    });
    if (!data.ok) {
      showBanner("err", data.error || "Não foi possível alterar o launcher.");
      addLog("error", data.error || "Erro ao alterar launcher.");
      return;
    }
    (data.logs || []).forEach(l => addLog(l.status, l.message));
    state.snapshot = data.snapshot;
    state.backups = data.backups || [];
    renderWorkspace();
    showBanner("ok", `${app.name} ativado com sucesso na TV!`);
  } catch (e) {
    addLog("error", e.message);
  }
}

async function restoreStockLauncher() {
  addLog("info", "Reativando launcher padrão do Android TV...");
  try {
    const { data } = await api("/api/device/launcher/switch", {
      serial: state.activeSerial,
      action: "restore_stock"
    });
    if (data.ok) {
      (data.logs || []).forEach(l => addLog(l.status, l.message));
      state.snapshot = data.snapshot;
      state.backups = data.backups || [];
      renderWorkspace();
      showBanner("ok", "Launcher padrão restaurado!");
    } else {
      addLog("error", data.error || "Falha ao restaurar launcher padrão.");
    }
  } catch (e) {
    addLog("error", e.message);
  }
}

function renderAllPackages() {
  const snap = state.snapshot;
  if (!snap) return;
  const query = document.getElementById("pkgSearchInput").value.trim().toLowerCase();
  const mode = document.getElementById("pkgFilterMode").value;
  const disabledSet = new Set(snap.disabledPackages);
  const protectedSet = new Set((state.catalog.protectedPackages || []).map(p => p.id));
  const stockSet = new Set(state.catalog.stockLaunchers || []);

  let pkgs = [...snap.installedPackages].sort();
  if (mode === "enabled") pkgs = pkgs.filter(p => !disabledSet.has(p));
  if (mode === "disabled") pkgs = pkgs.filter(p => disabledSet.has(p));
  if (mode === "xiaomi") pkgs = pkgs.filter(p => /xiaomi|mitv|miui|mibox|duokan/i.test(p));
  if (query) pkgs = pkgs.filter(p => p.toLowerCase().includes(query));

  document.getElementById("pkgCountLabel").textContent = `${pkgs.length} pacote(s)`;
  const list = document.getElementById("allPackagesList");
  list.innerHTML = pkgs.map(pkg => {
    const isDis = disabledSet.has(pkg);
    const isProt = protectedSet.has(pkg);
    const isStock = stockSet.has(pkg);
    let actionHtml = "";
    if (isProt) {
      actionHtml = `<span class="badge green">Protegido</span>`;
    } else if (isStock) {
      actionHtml = `<span class="badge orange">Use aba Launcher</span>`;
    } else if (isDis) {
      actionHtml = `<button class="btn btn-sm btn-success" onclick="toggleSinglePackage('${esc(pkg)}', true)">Reativar</button>`;
    } else {
      actionHtml = `<button class="btn btn-sm btn-danger" onclick="toggleSinglePackage('${esc(pkg)}', false)">Desativar</button>`;
    }
    return `
      <div class="all-pkg-row">
        <div>
          <span style="font-family: Consolas, monospace;">${esc(pkg)}</span>
          ${isDis ? '<span class="badge amber" style="margin-left: 6px;">Desativado</span>' : ''}
        </div>
        <div>${actionHtml}</div>
      </div>
    `;
  }).join("");
}

async function toggleSinglePackage(pkgId, enable) {
  addLog("info", `${enable ? "Reativando" : "Desativando"} ${pkgId}...`);
  try {
    const { data } = await api("/api/device/packages/toggle", {
      serial: state.activeSerial,
      packageId: pkgId,
      enable
    });
    if (data.ok) {
      addLog("ok", data.message);
      state.snapshot = data.snapshot;
      state.backups = data.backups || [];
      renderWorkspace();
    } else {
      addLog("error", data.error || data.message || "Falha ao alterar pacote.");
      showBanner("err", data.error || data.message);
    }
  } catch (e) {
    addLog("error", e.message);
  }
}

function renderBackups() {
  const container = document.getElementById("backupsList");
  if (!state.backups || state.backups.length === 0) {
    container.innerHTML = `<p class="muted">Nenhum backup salvo ainda para este aparelho. Um backup original é criado automaticamente antes da primeira alteração.</p>`;
    return;
  }
  container.innerHTML = state.backups.map(b => `
    <div class="backup-item">
      <div>
        <div class="row-wrap">
          <strong>${esc(b.label || b.id)}</strong>
          ${b.isBaseline ? '<span class="badge orange">Backup Original</span>' : '<span class="badge">Snapshot</span>'}
        </div>
        <div class="muted mt-8">
          Salvo em ${esc(b.createdAt)} • ${esc(b.friendlyModel)} (Android ${esc(b.androidVersion)}) • ${b.enabledCount} ativos / ${b.disabledCount} desativados
        </div>
      </div>
      <button class="btn btn-success" onclick="restoreBackup('${esc(b.id)}')">
        Restaurar Tudo
      </button>
    </div>
  `).join("");
}

async function restoreBackup(backupId) {
  if (!state.activeSerial) return;
  if (!confirm("Restaurar todos os pacotes e configurações para este backup?")) return;
  addLog("info", `Restaurando backup ${backupId} em ${state.activeSerial}...`);
  showBanner("info", "Restaurando pacotes e configurações originais...");
  try {
    const { data } = await api("/api/device/restore", { serial: state.activeSerial, backupId });
    if (data.ok) {
      (data.logs || []).forEach(l => addLog(l.status, l.message));
      state.snapshot = data.snapshot;
      renderWorkspace();
      showBanner("ok", "Restauração concluída com sucesso! Todos os pacotes e configurações foram restaurados.");
    } else {
      addLog("error", data.error || "Erro na restauração.");
      showBanner("err", data.error || "Erro na restauração.");
    }
  } catch (e) {
    addLog("error", e.message);
    showBanner("err", e.message);
  }
}

async function rebootActiveDevice() {
  if (!state.activeSerial) return;
  if (!confirm(`Reiniciar ${state.activeDeviceName} (${state.activeSerial}) agora?`)) return;
  addLog("info", `Enviando comando de reinicialização para ${state.activeSerial}...`);
  const { data } = await api("/api/device/reboot", { serial: state.activeSerial });
  if (data.ok) {
    addLog("ok", data.message);
    showBanner("ok", "Comando de reinicialização enviado. Aguarde ~30 segundos para reconectar.");
  } else {
    addLog("error", data.message || "Falha ao reiniciar.");
  }
}

document.addEventListener("DOMContentLoaded", () => {
  ["optAnimEnabled", "optDnsEnabled", "optTrimCaches", "optLimitBg"].forEach(id => {
    const el = document.getElementById(id);
    if (el) el.addEventListener("change", updateApplySummary);
  });
  init();
});
