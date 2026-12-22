import { api } from './api.js';
import { copyTextToClipboard } from './clipboard-data.js';
import { canSmartFit, displayModeControls, getDisplayModeVersion, viewerMatchTarget, windowsDisplayModes } from './display-mode.js';
import { languagePreference, selectLanguage, t } from './i18n.js';
import { canSwapCtrlCmd } from './input.js';

const $ = (id) => document.getElementById(id);

export function formatNetworkPath(path) {
  if (!path) return '';
  if (path === 'direct') return t('panel.direct');
  if (path.startsWith('relay:')) {
    const region = path.slice(6).trim();
    return region ? 'DERP (' + region + ')' : 'DERP';
  }
  return '';
}

function el(tag, text, css) {
  const n = document.createElement(tag);
  if (text) n.textContent = text;
  if (css) n.className = css;
  return n;
}

function rowIconSvg(d) {
  const ns = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(ns, 'svg');
  svg.setAttribute('viewBox', '0 0 16 16');
  svg.setAttribute('width', '14');
  svg.setAttribute('height', '14');
  svg.setAttribute('fill', 'none');
  svg.setAttribute('stroke', 'currentColor');
  svg.setAttribute('stroke-width', '1.75');
  svg.setAttribute('stroke-linecap', 'round');
  svg.setAttribute('stroke-linejoin', 'round');
  svg.setAttribute('aria-hidden', 'true');
  const path = document.createElementNS(ns, 'path');
  path.setAttribute('d', d);
  svg.append(path);
  return svg;
}

function segmentedField(parent, label, choices, selected, onChange) {
  const row = el('div', null, 'field');
  const group = el('div', null, 'segmented');
  group.setAttribute('role', 'group');
  group.setAttribute('aria-label', label);
  const buttons = [];
  for (const [value, title] of choices) {
    const button = el('button', title);
    button.type = 'button';
    button.setAttribute('aria-pressed', String(value === selected));
    button.onclick = () => {
      for (const item of buttons) item.setAttribute('aria-pressed', String(item === button));
      onChange(value);
    };
    buttons.push(button);
    group.append(button);
  }
  row.append(el('span', label), group);
  parent.append(row);
  return row;
}

function selectField(parent, label, choices, selected, onChange) {
  const row = el('label', null, 'field');
  const select = el('select');
  for (const [value, title] of choices) select.add(new Option(title, value));
  select.value = selected;
  select.onchange = () => onChange(select.value);
  row.append(el('span', label), select);
  parent.append(row);
  return row;
}

export function installPanels({
  panel,
  toolbar,
  zoom,
  smartFit,
  touchViewer,
  input,
  getHost,
  setHost,
  getDisplay,
  setDisplay,
  getPrefs,
  getSwapCtrlCmd,
  setSwapCtrlCmd,
  getCurrent,
  save,
  streamMode,
  codecName,
  selectDisplay,
  beginSelection,
  getSelectionGeneration,
  isSelectionCurrent,
  connect,
  load,
  refreshBadges,
  refreshHud,
  subscribeRtcStats,
  getLatestRtcStats,
  scheduleHide,
  clearHideTimer,
  onHostUpdate,
  onCodecChange,
  showToast,
  restoreStageFocus,
}) {
  const content = $('panelContent');
  let activeTrigger = null;
  let stopStats = null;
  let streamUpdates = Promise.resolve();
  let disposeModes = () => {};
  let syncDataSaverUi = null;
  let syncOpenDisplayPanel = null;
  let creatingVirtualDisplay = false;

  let update = null;
  const updateButton = $('updateButton');
  const busyUpdate = () => ['downloading', 'verifying', 'installing'].includes(update?.state);

  function refreshUpdate(next) {
    update = next;
    const state = update?.state || 'available';
    updateButton.hidden = !update || !(update.available || ['available', 'downloading', 'verifying', 'installing', 'error'].includes(state));
    updateButton.dataset.state = state;
    const pct = Math.round(Math.min(1, Math.max(0, Number(update?.progress) || 0)) * 100);
    updateButton.style.setProperty('--update-progress', state === 'downloading' ? pct : 30);
    updateButton.title = t('update.buttonTitle', { version: update?.available || '' });
    if (panel.open && activeTrigger === updateButton) {
      if (update) renderUpdate();
      else closePanel();
    }
  }

  function renderUpdate() {
    if (!update) return;
    content.replaceChildren();
    const card = el('div', null, 'updateCard');
    const header = el('div', null, 'updateHeader');
    header.append(el('span', t('update.panelTitle'), 'updateTitle'),
      el('span', update.available ? `v${update.available}` : '', 'updateVersion'));
    card.append(header);
    if (update.notes) card.append(el('div', update.notes, 'updateNotes'));
    if (busyUpdate()) {
      const wrap = el('div', null, 'updateProgressWrap');
      const track = el('div', null, 'updateProgressTrack');
      const fill = el('div', null, 'updateProgressFill');
      const pct = Math.round(Math.min(1, Math.max(0, Number(update.progress) || 0)) * 100);
      if (update.state === 'downloading') fill.style.transform = `scaleX(${pct / 100})`;
      else fill.classList.add('indeterminate');
      track.append(fill);
      wrap.append(track, el('div', t('update.' + update.state, { version: update.available, pct }), 'updateStatus'));
      card.append(wrap);
    }
    if (update.state === 'error') card.append(el('div', update.error || t('update.failed'), 'updateError'));
    if (!busyUpdate()) {
      const button = el('button', t('update.action'), 'updatePrimary');
      button.onclick = async () => {
        button.disabled = true;
        try {
          const result = await api('/api/update/install', 'POST');
          onHostUpdate(result.update);
        } catch (error) {
          onHostUpdate({ ...update, state: 'error', error: error.message });
        }
      };
      card.append(button);
    }
    content.append(card);
  }

  updateButton.onclick = () => {
    if (update && openPanel(t('update.panelTitle'), updateButton)) renderUpdate();
  };

  function closePanel() {
    if (!panel.open) return;
    disposeModes();
    panel.close();
  }

  function openPanel(title, trigger, kind = '') {
    if (!getPrefs() || !getDisplay()) return false;
    if (panel.open && activeTrigger === trigger) {
      closePanel();
      return false;
    }
    if (activeTrigger) activeTrigger.setAttribute('aria-expanded', 'false');
    stopStats?.();
    stopStats = null;
    input.releaseAll();
    disposeModes();
    syncDataSaverUi = null;
    syncOpenDisplayPanel = null;
    content.replaceChildren();
    if (kind) panel.dataset.kind = kind;
    else delete panel.dataset.kind;
    panel.setAttribute('aria-label', title);
    activeTrigger = trigger || null;
    if (activeTrigger) activeTrigger.setAttribute('aria-expanded', 'true');
    if (!panel.open) panel.show();
    placePanel();
    clearHideTimer();
    return true;
  }

  // 桌面端浮条可拖动，面板跟着触发按钮走：下方放不下就翻到上方，左右夹在窗口内。
  function placePanel() {
    const bar = !touchViewer && toolbar.getBoundingClientRect?.();
    if (!bar) return;
    const button = activeTrigger?.getBoundingClientRect();
    const half = panel.offsetWidth / 2;
    const center = panel.dataset.kind === 'menu' && button?.width ? button.left + half : bar.left + bar.width / 2;
    const above = bar.top + bar.height / 2 > innerHeight / 2;
    panel.style.left = Math.max(12 + half, Math.min(innerWidth - 12 - half, center)) + 'px';
    panel.style.top = above ? 'auto' : bar.bottom + 6 + 'px';
    panel.style.bottom = above ? innerHeight - bar.top + 6 + 'px' : 'auto';
    panel.style.maxHeight = (above ? bar.top : innerHeight - bar.bottom) - 18 + 'px';
  }
  if (!touchViewer) window.addEventListener('resize', () => { if (panel.open) placePanel(); });

  // items：[图标路径, 名称, 动作]，null 为分隔线。
  function openMenu(event, title, items) {
    const trigger = event.currentTarget;
    if (!openPanel(title, trigger, 'menu')) return;
    const menu = el('div');
    menu.setAttribute('role', 'menu');
    menu.setAttribute('aria-label', title);
    for (const item of items) {
      if (!item) {
        menu.append(el('hr'));
        continue;
      }
      const [icon, label, action] = item;
      const button = el('button');
      button.type = 'button';
      button.setAttribute('role', 'menuitem');
      button.append(rowIconSvg(icon), el('span', label));
      button.onclick = () => {
        closePanel();
        action();
      };
      menu.append(button);
    }
    menu.onkeydown = (e) => {
      const buttons = [...menu.querySelectorAll('button')];
      const at = buttons.indexOf(document.activeElement);
      const next = { ArrowDown: at + 1, ArrowUp: at - 1, Home: 0, End: -1 }[e.key];
      if (next === undefined) return;
      e.preventDefault();
      buttons.at(next % buttons.length).focus();
    };
    content.append(menu);
    placePanel();
    // 键盘打开时直接进入菜单；鼠标打开时焦点留在按钮上。
    if (event.detail === 0) menu.querySelector('button').focus();
  }

  panel.addEventListener('close', () => {
    if (panel.open) return;
    delete panel.dataset.kind;
    disposeModes();
    syncDataSaverUi = null;
    syncOpenDisplayPanel = null;
    stopStats?.();
    stopStats = null;
    const trigger = activeTrigger;
    if (activeTrigger) {
      activeTrigger.setAttribute('aria-expanded', 'false');
      activeTrigger = null;
    }
    restoreStageFocus?.(panel);
    if (trigger) restoreStageFocus?.(trigger);
    scheduleHide();
  });
  document.addEventListener('pointerdown', (e) => {
    if (!panel.open) return;
    if (panel.contains(e.target) || toolbar.contains(e.target)) return;
    closePanel();
  });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && panel.open) {
      e.preventDefault();
      closePanel();
    }
  });

  async function openDisplayPanel(trigger = $('displayButton')) {
    if (!openPanel(t('toolbar.display'), trigger, 'display')) return;
    const listBox = el('div', null, 'displaySection');
    content.append(listBox);

    const hostSnapshot = getHost();
    const clearDisplayError = () => listBox.querySelectorAll('.displayError').forEach((n) => n.remove());
    const showDisplayError = (msg) => {
      clearDisplayError();
      listBox.append(el('p', msg, 'sub displayError'));
    };

    const renderDisplayList = (hostData) => {
      const nodes = [];
      const activeDisplay = getDisplay();
      for (const d of hostData.displays || []) {
        const isCurrent = d.id === activeDisplay?.id;
        const row = el('div', null, 'displayRow' + (isCurrent ? ' active' : ''));
        const main = el('button', null, 'displayRowMain');
        main.type = 'button';
        main.disabled = isCurrent;
        if (isCurrent) main.setAttribute('aria-current', 'true');
        const info = el('span', null, 'rowInfo');
        const scaleText = Number((d.pixelWidth / d.width).toFixed(2)) + '×';
        info.append(
          el('span', d.name, 'rowTitle'),
          el('span', `${d.width} × ${d.height} · ${scaleText}`, 'rowMeta'),
        );
        main.append(info);
        main.onclick = () => {
          if (d.id === getDisplay()?.id) return;
          closePanel();
          selectDisplay(d, true);
        };

        const actions = el('div', null, 'displayRowActions');
        if (d.isVirtual && !smartFit?.active) {
          const remove = el('button', null, 'rowIconBtn danger');
          remove.type = 'button';
          remove.title = t('panel.removeVirtual');
          remove.setAttribute('aria-label', t('panel.removeVirtual'));
          remove.append(rowIconSvg('M4.5 4.5l7 7M11.5 4.5l-7 7'));
          remove.onclick = async () => {
            clearDisplayError();
            remove.disabled = true;
            const removalGeneration = getSelectionGeneration();
            try {
              await api('/api/displays/' + encodeURIComponent(d.id), 'DELETE');
              if (!isSelectionCurrent(removalGeneration)) return;
              closePanel();
              if (getDisplay()?.id === d.id) {
                const refreshed = await api('/api/status');
                if (!isSelectionCurrent(removalGeneration)) return;
                setHost(refreshed);
                const fallback = refreshed.displays.find((item) => item.primary) || refreshed.displays[0];
                if (fallback) await selectDisplay(fallback, true);
                else {
                  history.replaceState(null, '', '/');
                  await load();
                }
              }
            } catch (error) {
              remove.disabled = false;
              showDisplayError(error.message);
            }
          };
          actions.append(remove);
        }

        const link = el('a', null, 'rowIconBtn');
        link.href = '/display/' + encodeURIComponent(d.id);
        link.target = '_blank';
        link.rel = 'noopener';
        link.title = t('panel.openNewTab');
        link.setAttribute('aria-label', t('panel.openNamedNewTab', { name: d.name }));
        link.append(rowIconSvg('M5.5 4.5h6v6M11.5 4.5l-7 7'));
        actions.append(link);
        row.append(main, actions);
        nodes.push(row);
      }

      if (!smartFit?.active && hostData.virtualDisplays !== false && !(hostData.displays || []).some((d) => d.isVirtual)) {
        const add = el('button', t('panel.addVirtualRow'), 'addVirtualRow');
        add.type = 'button';
        add.title = t('panel.addVirtualTitle');
        add.disabled = creatingVirtualDisplay;
        add.onclick = async () => {
          if (creatingVirtualDisplay) return;
          clearDisplayError();
          creatingVirtualDisplay = true;
          add.disabled = true;
          const creationGeneration = beginSelection();
          closePanel();
          const driverHintTimer =
            hostData.platform === 'windows' && showToast
              ? setTimeout(() => {
                  if (isSelectionCurrent(creationGeneration)) showToast(t('panel.addingVirtualDriver'), 8000);
                }, 1000)
              : null;
          try {
            const created = await api('/api/displays', 'POST', viewerMatchTarget(hostData.platform, { virtual: true }));
            if (!isSelectionCurrent(creationGeneration)) return;
            await selectDisplay(created, true, creationGeneration);
          } catch (error) {
            if (!isSelectionCurrent(creationGeneration)) return;
            if (showToast) showToast(error.message, 5000);
            else showDisplayError(error.message);
          } finally {
            creatingVirtualDisplay = false;
            if (driverHintTimer) clearTimeout(driverHintTimer);
            const activeAdd = content.querySelector('.addVirtualRow');
            if (activeAdd) activeAdd.disabled = false;
          }
        };
        nodes.push(add);
      }
      listBox.replaceChildren(...nodes);
    };

    // Render cached displays immediately on open.
    renderDisplayList(hostSnapshot);

    const showModes = hostSnapshot.displayModes !== false && !smartFit?.active;
    let modeHost = null;
    const renderModeControls = (hostData) => {
      if (!modeHost || !showModes) return;
      disposeModes();
      modeHost.replaceChildren();
      const generation = getSelectionGeneration();
      const modeChanged = (updated, applied) => {
        if (!isSelectionCurrent(generation) || getDisplay()?.id !== updated.id) return;
        const currentHost = getHost();
        if (currentHost?.displays) {
          setHost({
            ...currentHost,
            displays: currentHost.displays.map((d) => (d.id === updated.id ? updated : d)),
          });
        }
        setDisplay(updated);
        refreshBadges();
        if (!touchViewer && getPrefs()) zoom.setViewMode(getPrefs().view);
        if (listBox.isConnected) {
          const activeMeta = listBox.querySelector('.displayRow.active .rowMeta');
          if (activeMeta) {
            const scaleText = Number((updated.pixelWidth / updated.width).toFixed(2)) + '×';
            activeMeta.textContent = `${updated.width} × ${updated.height} · ${scaleText}`;
          }
        } else if (applied) {
          syncOpenDisplayPanel?.(updated);
        }
        const connState = getCurrent()?.pc?.connectionState;
        if (applied && (updated.reconnectRequired || !getCurrent()?.id || connState === 'failed' || connState === 'disconnected' || connState === 'closed')) return connect();
      };
      if (hostData.platform === 'windows') {
        disposeModes = windowsDisplayModes(modeHost, getDisplay(), modeChanged, () => getCurrent()?.id);
      } else {
        disposeModes = displayModeControls(modeHost, getDisplay().id, modeChanged, hostData);
      }
    };
    syncOpenDisplayPanel = (updated) => {
      if (!listBox.isConnected || getDisplay()?.id !== updated.id) return;
      const activeMeta = listBox.querySelector('.displayRow.active .rowMeta');
      if (activeMeta) {
        const scaleText = Number((updated.pixelWidth / updated.width).toFixed(2)) + '×';
        activeMeta.textContent = `${updated.width} × ${updated.height} · ${scaleText}`;
      }
      if (!modeHost?.querySelector('fieldset:disabled')) renderModeControls(getHost());
    };
    if (!touchViewer || showModes) {
      content.append(el('div', null, 'panelDivider'));

      const controlsBox = el('div', null, 'controlsSection');
      content.append(controlsBox);
      if (!touchViewer) {
        const smart = smartFit && canSmartFit(hostSnapshot);
        const choices = [
          ['fit', t('panel.fit')],
          ['stretch', t('panel.stretch')],
          ['crop', t('panel.crop')],
          ['actual', t('panel.actual')],
        ];
        if (smart) choices.unshift(['smart', t('panel.smart')]);
        const selected = smartFit?.active ? 'smart' : zoom.viewMode;
        const row = selectField(controlsBox, t('panel.scale'), choices, selected, (mode) => {
          const prefs = getPrefs();
          if (!prefs) return;
          if (mode === 'smart') {
            if (creatingVirtualDisplay || modeHost?.querySelector('fieldset:disabled')) {
              row.querySelector('select').value = zoom.viewMode;
              showDisplayError(t('panel.smartBusy'));
              return;
            }
            beginSelection();
            closePanel();
            zoom.setViewMode('fit');
            smartFit.start();
          } else {
            if (smartFit?.active) {
              beginSelection();
              closePanel();
            }
            prefs.view = mode;
            save();
            zoom.setViewMode(mode);
          }
          refreshBadges();
        });
        if (smart) controlsBox.append(el('p', t('panel.smartDesc'), 'sub'));
      }
      if (showModes) {
        modeHost = el('div', null, 'modeHost');
        controlsBox.append(modeHost);
        renderModeControls(hostSnapshot);
      }
    }
    const generation = getSelectionGeneration();
    const listSignature = (h) =>
      JSON.stringify([
        h.virtualDisplays !== false,
        (h.displays || []).map((d) => [d.id, d.name, d.width, d.height, d.pixelWidth, d.pixelHeight, Boolean(d.isVirtual), Boolean(d.canRestore)]),
      ]);
    const initialSignature = listSignature(hostSnapshot);

    const statusVersion = getDisplayModeVersion();
    let latestHost;
    try {
      latestHost = await api('/api/status');
      if (!isSelectionCurrent(generation) || !listBox.isConnected) return;
      if (smartFit?.busy || statusVersion !== getDisplayModeVersion() || modeHost?.querySelector('fieldset:disabled')) return;
      setHost(latestHost);
    } catch (error) {
      if (listBox.isConnected) listBox.append(el('p', error.message, 'sub'));
      return;
    }
    const prevDisplay = getDisplay();
    if (!prevDisplay) return;
    const latestDisplay = (latestHost.displays || []).find((d) => d.id === prevDisplay.id);
    const displayChanged =
      latestDisplay &&
      (latestDisplay.width !== prevDisplay.width ||
        latestDisplay.height !== prevDisplay.height ||
        latestDisplay.pixelWidth !== prevDisplay.pixelWidth ||
        latestDisplay.pixelHeight !== prevDisplay.pixelHeight ||
        Boolean(latestDisplay.canRestore) !== Boolean(prevDisplay.canRestore) ||
        Boolean(latestDisplay.isVirtual) !== Boolean(prevDisplay.isVirtual));
    if (displayChanged) {
      setDisplay(latestDisplay);
      refreshBadges();
      if (!touchViewer && !smartFit?.active) zoom.setViewMode(getPrefs().view);
    }
    if (listSignature(latestHost) !== initialSignature) {
      renderDisplayList(latestHost);
    }
    if (displayChanged) {
      renderModeControls(latestHost);
    }
  }
  $('displayButton').onclick = () => openDisplayPanel($('displayButton'));

  function preference(key, value) {
    const prefs = getPrefs();
    if (prefs[key] === value) return;
    prefs[key] = value;
    if (key === 'codec') onCodecChange?.();
    save();
    refreshBadges();
    connect();
  }

  function updateLiveStream(payload) {
    const session = getCurrent();
    streamUpdates = streamUpdates.then(async () => {
      if (getCurrent() !== session) return;
      await applyLiveStream(payload);
    });
  }

  async function applyLiveStream(payload) {
    const current = getCurrent();
    if (current?.id) {
      try {
        await api('/api/sessions/' + encodeURIComponent(current.id) + '/stream', 'POST', payload);
        return;
      } catch {
      }
    }
    if (current !== getCurrent()) return;
    connect();
  }

  function setDataSaver(enabled) {
    const currentPrefs = getPrefs();
    if (!currentPrefs) return;
    currentPrefs.dataSaver = Boolean(enabled);
    const mode = streamMode(currentPrefs);
    currentPrefs.fps = mode.fps;
    save();
    refreshBadges();
    syncDataSaverUi?.(currentPrefs.dataSaver);
    updateLiveStream({
      fps: mode.fps,
      updateBitrate: true,
      maxBitrateMbps: mode.maxBitrateMbps,
    });
  }

  $('qualityButton').onclick = () => openStreamPanel($('qualityButton'));

  function openStreamPanel(trigger, statsOnly = false) {
    if (!openPanel(t(statsOnly ? 'toolbar.stats' : 'toolbar.stream'), trigger, statsOnly ? 'stats' : '')) return;
    const prefs = getPrefs();
    const modeRow = segmentedField(
      content,
      t('panel.streamMode'),
      [
        ['auto', t('panel.auto')],
        ['saver', t('panel.dataSaver')],
      ],
      prefs.dataSaver ? 'saver' : 'auto',
      (value) => setDataSaver(value === 'saver'),
    );
    const modeButtons = [...modeRow.querySelectorAll('.segmented button')];
    syncDataSaverUi = (isSaver) => {
      if (modeButtons[0]) modeButtons[0].setAttribute('aria-pressed', String(!isSaver));
      if (modeButtons[1]) modeButtons[1].setAttribute('aria-pressed', String(Boolean(isSaver)));
    };
    content.append(el('p', t('panel.streamModeDesc'), 'sub'));
    if (!touchViewer) {
      selectField(
        content,
        t('panel.streamScale'),
        [
          ['original', t('panel.streamOriginal')],
          ['balanced', t('panel.streamBalanced')],
          ['fast', t('panel.streamFast')],
        ],
        prefs.streamScale,
        (value) => {
          getPrefs().streamScale = value;
          save();
        },
      );
      content.append(el('p', t('panel.streamScaleDesc'), 'sub'));
    }
    segmentedField(
      content,
      t('panel.statsHud'),
      [
        ['off', t('panel.off')],
        ['on', t('panel.on')],
      ],
      prefs.hud ? 'on' : 'off',
      (v) => {
        const currentPrefs = getPrefs();
        if (!currentPrefs) return;
        currentPrefs.hud = v === 'on';
        save();
        refreshHud();
      },
    );
    if (getHost()?.platform === 'windows') {
      const cadBtn = el('button', t('panel.sendCad'), 'panelActionBtn');
      cadBtn.type = 'button';
      cadBtn.onclick = () => {
        input?.sendSas?.();
        closePanel();
      };
      content.append(cadBtn);
    }
    selectField(content, '语言 / Language', [
      ['zh-Hans', '简体中文'], ['en', 'English'], ['system', t('panel.systemLanguage')],
    ], languagePreference(), selectLanguage);
    const details = el('details');
    const summary = el('summary', t('panel.advanced'));
    details.append(summary);
    details.open = statsOnly;
    const browserCodecs = window.RTCRtpReceiver?.getCapabilities?.('video')?.codecs;
    const supported = (getHost().codecs || []).filter(
      (c) => !browserCodecs || browserCodecs.some((b) => codecName(b.mimeType) === codecName(c)),
    );
    const codecRow = selectField(
      details,
      t('panel.codec'),
      [['auto', t('panel.automatic')], ...supported.map((c) => [c, c])],
      prefs.codec,
      (v) => preference('codec', v),
    );
    const codecSelect = codecRow.querySelector('select');
    if (getDisplay()?.hdr === true) {
      segmentedField(details, t('panel.hdr'), [['off', t('panel.off')], ['on', t('panel.on')]],
        prefs.hdr ? 'on' : 'off', (v) => preference('hdr', v === 'on'));
    }
    if (canSwapCtrlCmd(getHost()?.platform, touchViewer)) {
      segmentedField(details, t('panel.swapCtrlCmd'), [['off', t('panel.off')], ['on', t('panel.on')]],
        getSwapCtrlCmd?.() ? 'on' : 'off', (v) => setSwapCtrlCmd?.(v === 'on'));
    }
    const readings = el('dl', null, 'readings');
    function reading(label) {
      const value = el('dd', t('panel.waitMedia'));
      readings.append(el('dt', label), value);
      return value;
    }
    const sender = reading(t('panel.encoder'));
    const receiver = reading(t('panel.decoder'));
    const network = reading(t('panel.connection'));
    const relayFixRow = el('dd', null, 'relay-fix-row');
    relayFixRow.hidden = true;
    const relayFixBtn = el('button', t('panel.relayFixAction'), 'relay-fix-btn');
    relayFixBtn.type = 'button';
    let relayCopyTimer = null;
    relayFixBtn.onclick = async () => {
      const path = formatNetworkPath(lastNetworkPath) || 'DERP';
      const detail = lastRttText ? ' (' + lastRttText + ')' : '';
      const host = getHost().name || 'this host';
      const prompt = t('panel.relayFixPrompt', { path, detail, host });
      await copyTextToClipboard(prompt);
      relayFixBtn.textContent = t('panel.relayFixCopied');
      clearTimeout(relayCopyTimer);
      relayCopyTimer = setTimeout(() => {
        relayFixBtn.textContent = t('panel.relayFixAction');
      }, 1800);
    };
    relayFixRow.append(relayFixBtn);
    readings.append(relayFixRow);
    details.append(readings);
    content.append(details);
    const wakeablePeers = getHost()?.wakeablePeers;
    if (Array.isArray(wakeablePeers) && wakeablePeers.length > 0) {
      const wolSection = el('div', null, 'wolSection');
      wolSection.append(el('div', t('wol.section'), 'wolTitle'));
      const wolList = el('div', null, 'wolList');
      const formatLastSeen = (raw) => {
        if (!raw || typeof raw !== 'string') return '';
        const ts = Date.parse(raw);
        if (!Number.isFinite(ts) || new Date(ts).getUTCFullYear() < 2000) return '';
        const elapsed = Math.max(0, Math.floor((Date.now() - ts) / 1000));
        if (elapsed < 60) return t('time.justNow');
        if (elapsed < 3600) return t('time.minAgo', { n: Math.floor(elapsed / 60) });
        if (elapsed < 86400) return t('time.hourAgo', { n: Math.floor(elapsed / 3600) });
        return t('time.dayAgo', { n: Math.floor(elapsed / 86400) });
      };
      for (const peer of wakeablePeers) {
        if (!peer?.mac) continue;
        const row = el('div', null, 'wolRow');
        const info = el('div', null, 'wolInfo');
        const rel = formatLastSeen(peer.lastSeen);
        const meta = rel ? `${t('wol.offline')} · ${rel}` : t('wol.offline');
        info.append(el('span', peer.name || peer.mac, 'wolName'), el('span', meta, 'wolMeta'));
        const btn = el('button', t('wol.wake'), 'wolBtn');
        btn.type = 'button';
        btn.onclick = async () => {
          btn.disabled = true;
          try {
            const payload = { mac: peer.mac };
            if (peer.broadcast) payload.broadcast = peer.broadcast;
            const res = await api('/api/wake', 'POST', payload);
            const via = res?.via || getHost()?.name || '';
            if (showToast) showToast(t('wol.sentVia', { host: via }), 4000);
          } catch (error) {
            if (showToast) showToast(error?.message || t('wol.failed'), 5000);
          } finally {
            btn.disabled = false;
          }
        };
        row.append(info, btn);
        wolList.append(row);
      }
      if (wolList.childElementCount > 0) {
        wolSection.append(wolList);
        content.append(wolSection);
      }
    }
    let previousSession, previousSender, previousReceiver, samplingSender;
    let lastNetworkPath = '';
    let lastRttText = '';
    let lastMbpsText = '';
    const renderNetwork = () => {
      network.textContent = join(formatNetworkPath(lastNetworkPath), lastRttText, lastMbpsText) || t('panel.waitNetwork');
      relayFixRow.hidden = !lastNetworkPath.startsWith('relay:');
    };
    const join = (...values) => values.filter(Boolean).join(' · ');
    const isVisible = (session) =>
      document.visibilityState === 'visible' &&
      session === getCurrent() &&
      panel.open &&
      details.open &&
      details.isConnected;

    function mediaReadout(record, implementation, efficient, timeKey, frameKey, previous) {
      const count = record[frameKey] - (previous?.[frameKey] ?? 0);
      const seconds = record[timeKey] - (previous?.[timeKey] ?? 0);
      return join(
        record[implementation],
        record[efficient] === true && 'HW',
        record.frameWidth && record.frameHeight && record.frameWidth + ' × ' + record.frameHeight,
        Number.isFinite(record.framesPerSecond) && Math.round(record.framesPerSecond) + ' fps',
        count > 0 && seconds >= 0 && `${((seconds * 1000) / count).toFixed(1)} ms/f`,
      );
    }
    async function readSender(session) {
      if (samplingSender || !session?.id || !isVisible(session)) return;
      samplingSender = true;
      try {
        const record = await api('/api/sessions/' + encodeURIComponent(session.id) + '/stats');
        if (!isVisible(session)) return;
        sender.textContent =
          mediaReadout(
            record,
            'encoderImplementation',
            'powerEfficientEncoder',
            'totalEncodeTime',
            'framesEncoded',
            previousSender,
          ) || t('panel.waitEncoder');
        lastNetworkPath = record.networkPath || '';
        renderNetwork();
        previousSender = record;
      } catch (error) {
        if (isVisible(session)) sender.textContent = error?.message || String(error);
      } finally {
        samplingSender = false;
      }
    }
    function applyReceiverReport(session, report) {
      if (session !== getCurrent() || !panel.open || !details.isConnected || !report) return;
      const inbound = [...report.values()].find(
        (r) => r.type === 'inbound-rtp' && r.kind === 'video',
      );
      if (!inbound) return;
      const codec = report.get(inbound.codecId)?.mimeType?.split('/')[1];
      if (codec && getPrefs()?.codec === 'auto')
        codecSelect.options[0].text = t('panel.automaticCodec', { codec });
      if (!details.open) return;
      const pair = report.get(report.get(inbound.transportId)?.selectedCandidatePairId);
      const dt = previousReceiver ? (inbound.timestamp - previousReceiver.timestamp) / 1000 : 0;
      const bits = (inbound.bytesReceived - previousReceiver?.bytesReceived) * 8;
      receiver.textContent = join(
        codec,
        mediaReadout(
          inbound,
          'decoderImplementation',
          'powerEfficientDecoder',
          'totalDecodeTime',
          'framesDecoded',
          previousReceiver,
        ),
        Number.isFinite(inbound.framesDropped) && t('panel.dropped', { count: inbound.framesDropped }),
      );
      lastRttText = Number.isFinite(pair?.currentRoundTripTime)
        ? `${Math.round(pair.currentRoundTripTime * 1000)} ms RTT`
        : '';
      lastMbpsText = dt > 0 && bits >= 0 ? (bits / 1e6 / dt).toFixed(1) + ' Mbps' : '';
      renderNetwork();
      previousReceiver = inbound;
    }
    const resetSessionStats = (session) => {
      if (session === previousSession) return;
      previousSession = session;
      previousReceiver = previousSender = null;
      lastNetworkPath = lastRttText = lastMbpsText = '';
    };
    const onStatsTick = (session, report, error) => {
      if (!session?.id || !isVisible(session)) return;
      resetSessionStats(session);
      if (error) receiver.textContent = error?.message || String(error);
      else if (report) applyReceiverReport(session, report);
      void readSender(session);
    };
    details.ontoggle = () => {
      stopStats?.();
      stopStats = null;
      if (!details.open) return;
      const session = getCurrent();
      if (session?.id && isVisible(session)) {
        resetSessionStats(session);
        const cached = getLatestRtcStats?.(session);
        if (cached) applyReceiverReport(session, cached);
        void readSender(session);
      }
      if (subscribeRtcStats) {
        stopStats = subscribeRtcStats(onStatsTick);
      }
    };
    const current = getCurrent();
    if (current) {
      const cached = getLatestRtcStats?.(current);
      if (cached) applyReceiverReport(current, cached);
      else current.pc.getStats().then((report) => applyReceiverReport(current, report)).catch((error) => {
        if (current === getCurrent() && panel.open && details.isConnected) receiver.textContent = error.message;
      });
    }
  }

  return { closePanel, openMenu, openStreamPanel, openDisplayPanel, refreshDisplay: (d) => syncOpenDisplayPanel?.(d), refreshUpdate, setDataSaver };
}
