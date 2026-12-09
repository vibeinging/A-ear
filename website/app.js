(function () {
  "use strict";

  const FALLBACK_RELEASE = {
    version: "v0.1.3",
    dmgName: "A-ear-0.1.3.dmg",
    dmgUrl: "https://github.com/vibeinging/A-ear/releases/download/v0.1.3/A-ear-0.1.3.dmg",
    sizeText: "12.1 MB",
    sha256: "ec6c19f0c851f999f34f3eaede916ac874eeb3bd4dcbafbb922bc89a0fb7eeb0",
    intelDmgName: "A-ear-0.1.3-intel-x86_64.dmg",
    intelDmgUrl: "https://github.com/vibeinging/A-ear/releases/download/v0.1.3/A-ear-0.1.3-intel-x86_64.dmg",
    intelSizeText: "7.2 MB",
    intelSha256: "9f32f1758a5d1d2ff361b3e06eccd8b37262f57a2e5c1032871bf60e417df60c"
  };

  let activeRelease = Object.assign({}, FALLBACK_RELEASE);

  function applyReleaseInfo(info) {
    document.querySelectorAll("[data-version-text]").forEach(function (el) {
      el.textContent = info.version;
    });
    document.querySelectorAll("[data-download-link]").forEach(function (el) {
      el.setAttribute("href", info.dmgUrl);
    });
    document.querySelectorAll("[data-dmg-meta]").forEach(function (el) {
      el.textContent = info.version + " · " + info.sizeText;
    });
    document.querySelectorAll("[data-intel-download-link]").forEach(function (el) {
      el.setAttribute("href", info.intelDmgUrl || info.dmgUrl);
    });
    document.querySelectorAll("[data-intel-meta]").forEach(function (el) {
      el.textContent = "x86_64 · " + (info.intelSizeText || info.sizeText);
    });
    const shaShort = document.getElementById("sha-short");
    if (shaShort && info.sha256) {
      shaShort.textContent = "SHA-256: " + info.sha256.slice(0, 12) + "…";
    }
  }

  async function syncLatestRelease() {
    try {
      const res = await fetch("https://api.github.com/repos/vibeinging/A-ear/releases/latest", {
        headers: { Accept: "application/vnd.github+json" }
      });
      if (!res.ok) return;
      const data = await res.json();
      if (!data || !Array.isArray(data.assets)) return;

      const dmgs = data.assets.filter(function (a) {
        return typeof a.name === "string" && a.name.toLowerCase().endsWith(".dmg");
      });
      if (!dmgs.length) return;

      const isIntel = function (a) {
        const lower = a.name.toLowerCase();
        return lower.includes("intel") || lower.includes("x86_64") || lower.includes("x64");
      };
      const isArm = function (a) {
        const lower = a.name.toLowerCase();
        return lower.includes("arm64") || lower.includes("apple-silicon");
      };
      const universalDmg = dmgs.find(function (a) { return !isIntel(a) && !isArm(a); }) || dmgs[0];
      const intelDmg = dmgs.find(isIntel) || universalDmg;

      if (!universalDmg || !universalDmg.browser_download_url) return;

      const formatSize = function (asset, fallback) {
        return asset && asset.size ? (asset.size / (1024 * 1024)).toFixed(1) + " MB" : fallback;
      };
      const extractDigest = function (asset, fallback) {
        if (asset && typeof asset.digest === "string" && asset.digest.startsWith("sha256:")) {
          return asset.digest.slice(7);
        }
        return fallback;
      };

      activeRelease = {
        version: data.tag_name || FALLBACK_RELEASE.version,
        dmgName: universalDmg.name,
        dmgUrl: universalDmg.browser_download_url,
        sizeText: formatSize(universalDmg, FALLBACK_RELEASE.sizeText),
        sha256: extractDigest(universalDmg, FALLBACK_RELEASE.sha256),
        intelDmgName: intelDmg.name,
        intelDmgUrl: intelDmg.browser_download_url,
        intelSizeText: formatSize(intelDmg, FALLBACK_RELEASE.intelSizeText),
        intelSha256: extractDigest(intelDmg, FALLBACK_RELEASE.intelSha256)
      };
      applyReleaseInfo(activeRelease);
    } catch (_) {
      // Keep fallback release silently when offline or API rate-limited.
    }
  }

  function initChecksumCopy() {
    const btn = document.getElementById("copy-sha-btn");
    if (!btn) return;
    btn.addEventListener("click", async function () {
      const label = document.getElementById("sha-short");
      try {
        await navigator.clipboard.writeText(activeRelease.sha256);
        if (label) label.textContent = "已复制完整 SHA-256";
      } catch (_) {
        if (label) label.textContent = activeRelease.sha256.slice(0, 20) + "…";
      }
      setTimeout(function () {
        if (label) label.textContent = "SHA-256: " + activeRelease.sha256.slice(0, 12) + "…";
      }, 2000);
    });
  }

  function initStageTabs() {
    const tabs = Array.from(document.querySelectorAll(".stage-tab"));
    const panels = Array.from(document.querySelectorAll(".stage-panel"));
    if (!tabs.length) return;

    function activateTab(targetId) {
      tabs.forEach(function (tab) {
        const selected = tab.getAttribute("data-target") === targetId;
        tab.setAttribute("aria-selected", selected ? "true" : "false");
      });
      panels.forEach(function (panel) {
        panel.classList.toggle("is-active", panel.id === targetId);
      });
    }

    tabs.forEach(function (tab) {
      tab.addEventListener("click", function () {
        const target = tab.getAttribute("data-target");
        if (target) activateTab(target);
      });
    });
  }

  function initDualTrackSimulator() {
    const micCanvas = document.getElementById("meter-mic");
    const sysCanvas = document.getElementById("meter-sys");
    if (!micCanvas || !sysCanvas) return;

    const statusLed = document.getElementById("sim-led");
    const statusText = document.getElementById("sim-status-text");
    const micStateLabel = document.getElementById("mic-track-state");
    const sysStateLabel = document.getElementById("sys-track-state");
    const privacyNote = document.getElementById("sim-privacy-note");
    const streamContainer = document.getElementById("sim-stream-lines");
    const summaryBox = document.getElementById("sim-summary-box");

    let mode = "meetingsOnly"; // "meetingsOnly" | "continuous"
    let scenario = "call";     // "idle" | "call" | "summary" | "bystander"
    let tick = 0;

    const SCENARIOS = {
      idle: {
        recording: false,
        title: "静默待命中 · 平时完全不开麦",
        micText: "0 dB · 已关闭",
        sysText: "0 dB · 待监测",
        lines: [
          { time: "14:00:00", spk: "系统", cls: "spk-bystander", text: "当前处于「仅通话自动录」待命态：零麦克风采集、零磁盘写入，等待微信/飞书/腾讯会议/浏览器通话唤醒。" }
        ],
        showSummary: false
      },
      call: {
        recording: true,
        title: "检测到飞书语音通话 · 双轨物理分声道录制中",
        micText: "左声道 L · 实时采集中",
        sysText: "右声道 R · 系统回环中",
        lines: [
          { time: "14:12:04", spk: "对方", cls: "spk-peer", text: "专有云那边原始流水不能出机房，但清洗后的中间结果表可以走审批同步。" },
          { time: "14:12:11", spk: "我", cls: "spk-me", text: "明白，那第一期我们先用确定性脚本把会员日报自动化打通，我今天拉一下库表清单。" },
          { time: "14:12:19", spk: "对方", cls: "spk-peer", text: "可以，趋势解读和异常波动提醒放到第二期接本地大模型。" }
        ],
        showSummary: false
      },
      summary: {
        recording: false,
        title: "通话挂断 30 秒 · 已离线转写并生成纪要与待办",
        micText: "已落盘 · 16kHz AAC",
        sysText: "已分离 · 零串轨",
        lines: [
          { time: "14:12:04", spk: "对方", cls: "spk-peer", text: "专有云那边原始流水不能出机房，但清洗后的中间结果表可以走审批同步。" },
          { time: "14:12:11", spk: "我", cls: "spk-me", text: "明白，那第一期我们先用确定性脚本把会员日报自动化打通，我今天拉一下库表清单。" }
        ],
        showSummary: true
      },
      bystander: {
        recording: true,
        title: "全天记忆模式 · CAM++ 本机声纹识别为「旁听」",
        micText: "环境麦克风 · 未匹配「我」",
        sysText: "无通话回环",
        lines: [
          { time: "15:28:10", spk: "旁听", cls: "spk-bystander", text: "隔壁工位：下周团建订哪家餐厅？记得下午把报销单贴一下。" },
          { time: "15:28:16", spk: "声纹引擎", cls: "spk-bystander", text: "本机 CAM++ 声纹比对未检测到「我」参与发言 → 自动折叠为旁听片段，不触发 AI 总结，不污染待办清单。" }
        ],
        showSummary: false
      }
    };

    function renderScenario() {
      const cfg = SCENARIOS[scenario];
      if (statusLed) statusLed.classList.toggle("is-recording", cfg.recording);
      if (statusText) statusText.textContent = cfg.title;
      if (micStateLabel) micStateLabel.textContent = cfg.micText;
      if (sysStateLabel) sysStateLabel.textContent = cfg.sysText;

      if (privacyNote) {
        privacyNote.textContent = mode === "meetingsOnly"
          ? "当前模式：仅通话自动录。不开会时完全静默零录音；监测到通话自动开启双轨分声道，蓝牙耳机音质不受影响。"
          : "当前模式：全天持续记忆。支持 8 秒本机声纹过滤办公室旁人闲聊，离开工位可由 iPhone / Watch 隐蔽续录并加密回传。";
      }

      if (streamContainer) {
        streamContainer.innerHTML = cfg.lines.map(function (item) {
          return (
            '<div class="stream-line">' +
              '<span class="stream-time">' + item.time + "</span>" +
              '<span class="spk-pill ' + item.cls + '">' + item.spk + "</span>" +
              "<span>" + item.text + "</span>" +
            "</div>"
          );
        }).join("");
      }

      if (summaryBox) {
        summaryBox.hidden = !cfg.showSummary;
      }

      document.querySelectorAll("[data-sim-action]").forEach(function (btn) {
        const act = btn.getAttribute("data-sim-action");
        btn.classList.toggle("is-primary", act === scenario);
      });
    }

    document.querySelectorAll("[data-sim-mode]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        mode = btn.getAttribute("data-sim-mode") || "meetingsOnly";
        document.querySelectorAll("[data-sim-mode]").forEach(function (b) {
          b.classList.toggle("is-active", b === btn);
        });
        scenario = mode === "meetingsOnly" ? "idle" : "bystander";
        renderScenario();
      });
    });

    document.querySelectorAll("[data-sim-action]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        const next = btn.getAttribute("data-sim-action");
        if (!next) return;
        if (next === "bystander" && mode !== "continuous") {
          mode = "continuous";
          document.querySelectorAll("[data-sim-mode]").forEach(function (b) {
            b.classList.toggle("is-active", b.getAttribute("data-sim-mode") === "continuous");
          });
        }
        scenario = next;
        renderScenario();
      });
    });

    function drawMeter(canvas, activeLevel, activeColor) {
      const dpr = window.devicePixelRatio || 1;
      const rect = canvas.getBoundingClientRect();
      if (rect.width === 0 || rect.height === 0) return;
      const w = Math.round(rect.width * dpr);
      const h = Math.round(rect.height * dpr);
      if (canvas.width !== w || canvas.height !== h) {
        canvas.width = w;
        canvas.height = h;
      }
      const ctx = canvas.getContext("2d");
      if (!ctx) return;
      ctx.clearRect(0, 0, w, h);

      const bars = 22;
      const gap = 3 * dpr;
      const padX = 6 * dpr;
      const availW = w - padX * 2 - gap * (bars - 1);
      const barW = Math.max(2 * dpr, availW / bars);

      for (let i = 0; i < bars; i++) {
        const wave = Math.sin(tick * 0.14 + i * 0.55) * 0.25 + 0.75;
        const threshold = (i + 1) / bars;
        const lit = activeLevel > 0.02 && activeLevel * wave >= threshold * 0.78;
        const barH = lit ? Math.max(5 * dpr, h * (0.34 + 0.48 * wave)) : 4 * dpr;
        const x = padX + i * (barW + gap);
        const y = (h - barH) / 2;

        ctx.fillStyle = lit ? activeColor : "rgba(15, 23, 42, 0.10)";
        ctx.beginPath();
        ctx.roundRect(x, y, barW, barH, barW / 2);
        ctx.fill();
      }
    }

    const prefersReducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

    function animate() {
      tick += 1;
      let micLevel = 0;
      let sysLevel = 0;
      if (scenario === "call") {
        const turn = Math.sin(tick * 0.045);
        micLevel = turn > -0.15 ? 0.68 + 0.28 * Math.sin(tick * 0.19) : 0.14;
        sysLevel = turn <= 0.15 ? 0.72 + 0.24 * Math.cos(tick * 0.17) : 0.12;
      } else if (scenario === "bystander") {
        micLevel = 0.36 + 0.15 * Math.sin(tick * 0.12);
        sysLevel = 0;
      }
      drawMeter(micCanvas, micLevel, "#f77342");
      drawMeter(sysCanvas, sysLevel, "#3082f5");

      if (!prefersReducedMotion) {
        requestAnimationFrame(animate);
      }
    }

    renderScenario();
    animate();
  }

  document.addEventListener("DOMContentLoaded", function () {
    applyReleaseInfo(activeRelease);
    syncLatestRelease();
    initChecksumCopy();
    initStageTabs();
    initDualTrackSimulator();
  });
})();
