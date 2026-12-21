extension WebDashboardAssets {
    static let loginJS = """
    (function() {
      const canvas = document.getElementById('nebula-canvas');
      if (!canvas) return;
      const ctx = canvas.getContext('2d');
      if (!ctx) return;
      
      const viewport = () => window.visualViewport || window;
      const resizeCanvas = () => {
        const vv = viewport();
        width = canvas.width = Math.ceil(vv.width || window.innerWidth);
        height = canvas.height = Math.ceil(vv.height || window.innerHeight);
      };
      let width = 0;
      let height = 0;
      resizeCanvas();

      const saluteLayer = document.querySelector('.salute-layer');
      const saluteEnabled = document.body?.dataset.saluteEasterEgg === 'true';
      const prefersReducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)');
      let lastSaluteAt = 0;

      function spawnSalutes() {
        if (!saluteLayer) return;

        const now = Date.now();
        if (now - lastSaluteAt < 650) return;
        lastSaluteAt = now;

        const count = prefersReducedMotion.matches ? 12 : 36;
        for (let i = 0; i < count; i++) {
          const salute = document.createElement('span');
          salute.className = 'salute';
          salute.textContent = '🫡';
          salute.style.left = `${10 + Math.random() * 80}%`;
          salute.style.setProperty('--drift', `${Math.random() * 180 - 90}px`);
          salute.style.setProperty('--rise', `${240 + Math.random() * 180}px`);
          salute.style.setProperty('--spin', `${Math.random() * 42 - 21}deg`);
          salute.style.setProperty('--scale', `${0.72 + Math.random() * 0.72}`);
          salute.style.animationDuration = `${3.1 + Math.random() * 1.4}s`;
          salute.style.animationDelay = `${Math.random() * 0.35}s`;
          saluteLayer.appendChild(salute);
          window.setTimeout(() => salute.remove(), 5200);
        }
      }

      document.addEventListener('keydown', (event) => {
        if (!saluteEnabled || event.key.toLowerCase() !== 'f') return;
        if (event.metaKey || event.ctrlKey || event.altKey) return;

        const target = event.target;
        const isTyping = target && (
          target.matches?.('input, textarea, select') ||
          target.isContentEditable
        );
        if (isTyping) return;

        event.preventDefault();
        spawnSalutes();
      });
      
      const cloudColors = [
        { r: 145, g: 70,  b: 255 },
        { r: 86,  g: 188, b: 255 },
        { r: 255, g: 59,  b: 48  },
        { r: 32,  g: 140, b: 255 },
        { r: 167, g: 143, b: 242 },
        { r: 22,  g: 105, b: 221 }
      ];
      
      const clouds = [];
      for (let i = 0; i < 6; i++) {
        const color = cloudColors[i % cloudColors.length];
        clouds.push({
          x: Math.random() * width,
          y: Math.random() * height,
          r: 150 + Math.random() * 250,
          vx: (Math.random() - 0.5) * 0.4,
          vy: (Math.random() - 0.5) * 0.4,
          color: color
        });
      }
      
      const stars = [];
      for (let i = 0; i < 150; i++) {
        stars.push({
          x: Math.random() * width,
          y: Math.random() * height,
          r: 0.5 + Math.random() * 1.2,
          alpha: 0.1 + Math.random() * 0.9,
          twinkleSpeed: (0.005 + Math.random() * 0.015) * (Math.random() > 0.5 ? 1 : -1)
        });
      }
      
      function draw() {
        ctx.clearRect(0, 0, width, height);
        
        ctx.globalCompositeOperation = 'screen';
        for (const cloud of clouds) {
          cloud.x += cloud.vx;
          cloud.y += cloud.vy;
          
          if (cloud.x - cloud.r > width) cloud.x = -cloud.r;
          else if (cloud.x + cloud.r < 0) cloud.x = width + cloud.r;
          if (cloud.y - cloud.r > height) cloud.y = -cloud.r;
          else if (cloud.y + cloud.r < 0) cloud.y = height + cloud.r;
          
          const grad = ctx.createRadialGradient(cloud.x, cloud.y, 0, cloud.x, cloud.y, cloud.r);
          const c = cloud.color;
          grad.addColorStop(0, `rgba(${c.r}, ${c.g}, ${c.b}, 0.15)`);
          grad.addColorStop(1, `rgba(${c.r}, ${c.g}, ${c.b}, 0)`);
          
          ctx.beginPath();
          ctx.arc(cloud.x, cloud.y, cloud.r, 0, Math.PI * 2);
          ctx.fillStyle = grad;
          ctx.fill();
        }
        
        ctx.globalCompositeOperation = 'source-over';
        for (const star of stars) {
          star.y -= 0.05;
          if (star.y < 0) {
            star.y = height;
            star.x = Math.random() * width;
          }
          
          star.alpha += star.twinkleSpeed;
          if (star.alpha >= 1.0) {
            star.alpha = 1.0;
            star.twinkleSpeed = -Math.abs(star.twinkleSpeed);
          } else if (star.alpha <= 0.1) {
            star.alpha = 0.1;
            star.twinkleSpeed = Math.abs(star.twinkleSpeed);
          }
          
          ctx.beginPath();
          ctx.arc(star.x, star.y, star.r, 0, Math.PI * 2);
          ctx.fillStyle = `rgba(255, 255, 255, ${star.alpha})`;
          ctx.fill();
        }
        
      }

      let frame = null;
      function animate() {
        draw();
        frame = prefersReducedMotion.matches ? null : requestAnimationFrame(animate);
      }

      function resize() {
        resizeCanvas();
        // Resizing clears the canvas, even when animation is paused.
        if (prefersReducedMotion.matches) draw();
      }

      window.addEventListener('resize', resize);
      window.visualViewport?.addEventListener('resize', resize);
      prefersReducedMotion.addEventListener('change', () => {
        if (frame !== null) cancelAnimationFrame(frame);
        animate();
      });
      animate();
    })();
    """

    /// Login logo echoing the app icon: a faceted purple gem with a pickaxe
    /// resting on it, plus sparkles. Inline SVG so it's crisp at any size and
    /// CSP-safe (markup, not script).
    private static let gemMark = """
    <svg viewBox="0 0 64 64" xmlns="http://www.w3.org/2000/svg" aria-hidden="true">
      <!-- gem body + facets -->
      <polygon points="32,25 46,31 52,44 40,57 22,57 12,42 20,29" fill="#cdc0f7"/>
      <polygon points="32,25 46,31 36,41" fill="#b6a4f4"/>
      <polygon points="32,25 36,41 20,29" fill="#ded5fb"/>
      <polygon points="20,29 36,41 12,42" fill="#a994ef"/>
      <polygon points="46,31 52,44 36,41" fill="#9d86ec"/>
      <polygon points="12,42 36,41 22,57" fill="#8f78e6"/>
      <polygon points="36,41 52,44 40,57" fill="#7f62de"/>
      <polygon points="36,41 40,57 22,57" fill="#9d88ea"/>
      <!-- pickaxe handle then head -->
      <path d="M27 12 L48 33" stroke="#b9b3cf" stroke-width="7" stroke-linecap="round"/>
      <path d="M27 12 L48 33" stroke="#f0eefa" stroke-width="5" stroke-linecap="round"/>
      <path d="M8 27 Q26 2 53 15" fill="none" stroke="#cfcbe2" stroke-width="7" stroke-linecap="round"/>
      <path d="M9 26 Q26 4 52 15" fill="none" stroke="#ece9f7" stroke-width="4" stroke-linecap="round"/>
      <!-- sparkles -->
      <path d="M13 14 l1.2 3 3 1.2 -3 1.2 -1.2 3 -1.2 -3 -3 -1.2 3 -1.2 Z" fill="#ffffff" opacity="0.95"/>
      <path d="M55 24 l0.9 2.2 2.2 0.9 -2.2 0.9 -0.9 2.2 -0.9 -2.2 -2.2 -0.9 2.2 -0.9 Z" fill="#ffffff" opacity="0.8"/>
      <path d="M18 50 l0.7 1.8 1.8 0.7 -1.8 0.7 -0.7 1.8 -0.7 -1.8 -1.8 -0.7 1.8 -0.7 Z" fill="#ffffff" opacity="0.6"/>
    </svg>
    """

    /// Inline brand marks (markup, not scripts — fine under the strict CSP).
    private static let discordMark = """
    <svg class="mark" viewBox="0 0 127.14 96.36" xmlns="http://www.w3.org/2000/svg" fill="currentColor" aria-hidden="true"><path d="M107.7,8.07A105.15,105.15,0,0,0,81.47,0a72.06,72.06,0,0,0-3.36,6.83A97.68,97.68,0,0,0,49,6.83,72.37,72.37,0,0,0,45.64,0,105.89,105.89,0,0,0,19.39,8.09C2.79,32.65-1.71,56.6.54,80.21h0A105.73,105.73,0,0,0,32.71,96.36,77.7,77.7,0,0,0,39.6,85.25a68.42,68.42,0,0,1-10.85-5.18c.91-.66,1.8-1.34,2.66-2a75.57,75.57,0,0,0,64.32,0c.87.71,1.76,1.39,2.66,2a68.68,68.68,0,0,1-10.87,5.19,77,77,0,0,0,6.89,11.1A105.25,105.25,0,0,0,126.6,80.22h0C129.24,52.84,122.09,29.11,107.7,8.07ZM42.45,65.69C36.18,65.69,31,60,31,53s5-12.74,11.43-12.74S54,46,53.89,53,48.84,65.69,42.45,65.69Zm42.24,0C78.41,65.69,73.25,60,73.25,53s5-12.74,11.44-12.74S96.23,46,96.12,53,91.08,65.69,84.69,65.69Z"/></svg>
    """

    private static let twitchMark = """
    <svg class="mark" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg" fill="currentColor" aria-hidden="true"><path fill-rule="evenodd" d="M6 0 1.714 4.286V19.714H6.857V24l4.286-4.286h3.428L22.286 12V0Zm14.571 11.143-3.428 3.428h-3.429l-3 3v-3H6.857V1.714h13.714ZM11.571 4.714h1.715v5.143h-1.715Zm4.715 0H18v5.143h-1.714Z"/></svg>
    """

    // The public invitation and the authenticated request share the same design.
    static let invitationIcon = """
    <picture><source srcset="/app/logo-light.png?v=\(assetVersion)" media="(prefers-color-scheme: light)">
      <img class="invite-icon" src="/app/logo-dark.png?v=\(assetVersion)" width="84" height="84" alt="">
    </picture>
    """

    static let invitationNote = """
    <aside class="invite-note">
      <span class="invite-shield" aria-hidden="true"><!-- @license lucide-static v0.460.0 - ISC --> <svg aria-hidden="true" class="lucide lucide-shield-check" xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" > <path d="M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z" /> <path d="m9 12 2 2 4-4" /> </svg></span>
      <div>
        <strong>Before you connect</strong>
        <p>Confirm the address with a host you trust. If you approve, Twitch gives their Mac an access token. Never share your activation code.</p>
        <a class="invite-help" href="https://swiftminer.app/help/invited-to-swiftminer/" target="_blank" rel="noreferrer">What am I approving?</a>
      </div>
    </aside>
    """

    static let invitationCSS = """
    body.invitation, body:has([data-layout=setup]) {
      color-scheme: light; --paper: #f5f3f8; --panel: #ffffffef; --inset: #f7f5fa; --text: #1c1822;
      --muted: #655e6d; --accent: #7044d0; --line: #2b1e371c; color: var(--text);
      margin: 0; padding: clamp(18px,4vh,46px) 16px; min-height: 100svh;
      font: 15px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif;
      -webkit-font-smoothing: antialiased; font-optical-sizing: auto;
      background: radial-gradient(circle at 50% 0%,#7f50dc24,transparent 42rem),var(--paper);
    }
    @media (prefers-color-scheme: dark) {
      body.invitation, body:has([data-layout=setup]) {
        color-scheme: dark; --paper: #100c17; --panel: #1d1726f2; --inset: #241d2f;
        --text: #f7f3fb; --muted: #beb5c6; --accent: #bc9eff; --line: #ffffff1a;
      }
    }
    .invitation *, .invitation { box-sizing: border-box; }
    @media (min-width: 600px) {
      body.invitation, body:has([data-layout=setup]) { padding-top: clamp(24px, 50svh - 320px, 140px); }
    }
    .invitation main, .shell[data-layout=setup] {
      max-width: 556px; margin: 0 auto; position: relative; background: var(--panel);
      border: 1px solid var(--line); border-radius: 26px; box-shadow: 0 22px 70px #27193724;
    }
    [data-layout=setup] .workspace { padding: 0; }
    [data-layout=setup] header { position: absolute; top: 10px; right: 10px; z-index: 2; padding: 0; background: none; border: 0; }
    [data-layout=setup] .brand { display: none; }
    [data-layout=setup] .account-menu-btn { color: var(--muted); }
    [data-layout=setup] .account-menu-pop { color: #f7f3fb; }
    [data-layout=setup] .dashboard-notice {
      width: auto; margin: 60px 20px 0; padding: 14px 18px; color: var(--text);
      background: var(--inset); border-color: var(--line); border-radius: 14px;
    }
    [data-layout=setup] .dashboard-notice .text-action { color: var(--accent); }
    .invite { text-align: center; padding: clamp(28px,5vw,44px) clamp(20px,5vw,40px) 30px; overflow-wrap: anywhere; }
    .missing-miner { padding-top: 64px; }
    .invite-icon { display: block; margin: 0 auto 20px; border-radius: 19px; box-shadow: 0 10px 26px #653cb932; }
    .invite .invite-label { color: var(--accent); font-size: 15px; font-weight: 550; margin: 0 auto 6px; }
    .invite :is(h1,h2) {
      margin: 0 auto; font-size: clamp(26px,6.5vw,36px); font-weight: 620; line-height: 1.15;
      letter-spacing: -.018em; text-wrap: balance;
    }
    .invite-copy {
      margin: 12px auto 0; max-width: 380px; color: var(--muted);
      font-size: clamp(16px,3vw,17px); line-height: 1.5; text-wrap: balance;
    }
    .invite .onboarding-actions { display: grid; gap: 10px; margin-top: 24px; justify-content: stretch; }
    .invite .onboarding-actions:empty { display: none; }
    .invite .btn-primary {
      display: flex; justify-content: center; align-items: center; gap: 10px; background: #9146ff;
      box-shadow: 0 5px 14px #9146ff29; min-height: 50px; color: white; border: 0; border-radius: 13px;
      font: inherit; font-size: 16px; font-weight: 600; text-decoration: none; cursor: pointer; height: auto; padding: 10px;
    }
    .invite .mark { width: 19px; height: 19px; }
    .invite .btn-primary:hover { background: #8040dc; filter: none; }
    .invite .btn-secondary, .invite .activation-code { background: var(--inset); color: var(--text); border: 1px solid var(--line); }
    .invite .activation-code { user-select: all; }
    .invite .btn-secondary:only-child { min-height: 52px; }
    .invite-hint { margin: 12px auto 0; color: var(--muted); font-size: 13px; }
    .invite-note {
      display: grid; grid-template-columns: auto minmax(0,1fr); gap: 14px; align-items: start;
      padding: 18px; margin: 26px auto 0; border-radius: 16px; text-align: left;
      background: var(--inset); font-size: 14px; line-height: 1.5;
    }
    .invite-shield {
      display: grid; place-items: center; width: 36px; height: 36px; border-radius: 50%;
      background: color-mix(in srgb,var(--accent) 12%,transparent); color: var(--accent);
    }
    .invite-shield svg { width: 21px; height: 21px; }
    .invite-note strong {
      display: flex; align-items: center; min-height: 36px; font-size: 15px; font-weight: 600; color: var(--text);
    }
    .invite-note p { color: var(--muted); margin: 0; text-wrap: pretty; }
    .invite-help {
      display: inline-block; margin-top: 8px; font-weight: 550; color: var(--accent);
      text-decoration: underline; text-underline-offset: 3px; text-decoration-color: transparent;
    }
    .invite-help:hover, .invite-help:focus-visible { text-decoration-color: currentColor; }
    [data-layout=setup] .portal-footer {
      display: flex; flex-wrap: wrap; gap: 8px; align-items: center; color: var(--muted);
      border-top: 1px solid var(--line); padding: 17px clamp(20px,5vw,40px);
      justify-content: center; font-size: 12px;
    }
    @media (max-width: 480px) {
      .invite-icon { width: 66px; height: 66px; margin-bottom: 16px; }
      .invite-note { padding: 16px; gap: 10px; align-items: center; }
      .invite-shield { width: 30px; height: 30px; }
      .invite-shield svg { width: 18px; height: 18px; }
      .invite-note strong { min-height: 30px; }
      .invite-note > div { display: contents; }
      .invite-note p { grid-column: 1 / -1; }
      .invite-help { grid-column: 1 / -1; margin-top: 0; justify-self: start; }
    }
    """

    // Keep the website's falling confetti behind the public invitation only.
    private static let invitationConfettiCSS = """
    .confetti {
      position: fixed; inset: 0; overflow: hidden; pointer-events: none;
      mask-image: linear-gradient(#000 35%, #0007 70%, transparent);
    }
    .confetti i {
      position: absolute; top: -16px; left: var(--x); width: 8px; height: 12px; border-radius: 2px;
      animation: confetti-fall var(--duration) linear var(--delay) infinite;
      --peak: .62;
    }
    @keyframes confetti-fall {
      0% { transform: translate3d(0,0,0) rotate(0deg); opacity: 0; }
      8%, 80% { opacity: var(--peak); }
      100% { transform: translate3d(var(--edge-drift, var(--drift)),calc(100vh + 32px),0) rotate(var(--spin)); opacity: 0; }
    }
    @media (prefers-color-scheme: dark) { .confetti i { --peak: .78; } }
    /* Keep a few pieces visible in the narrow margins beside the card. */
    @media (max-width: 680px) {
      .confetti i:nth-child(6n+1) { left: 4px; --edge-drift: 2px; }
      .confetti i:nth-child(6n+4) { left: calc(100% - 12px); --edge-drift: -2px; }
    }
    @media (prefers-reduced-motion: reduce) {
      .confetti i { animation: none; opacity: .55; transform: translate3d(var(--edge-drift, var(--drift)),var(--rest),0) rotate(var(--spin)); }
    }
    """

    static func invitePage(code: String) -> String {
        // Only server-issued hex tokens may enter the sign-in URL.
        guard code.utf8.count == 64, code.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return "" }
        return """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta name="robots" content="noindex">
          <meta name="referrer" content="no-referrer">
          <title>You’re invited to SwiftMiner</title>
          <meta property="og:title" content="You’re invited to SwiftMiner">
          <meta property="og:description" content="Connect your Twitch account to a friend’s SwiftMiner.">
          <link rel="icon" href="/app/logo-dark.png?v=\(assetVersion)">
          <style>\(invitationCSS)\(invitationConfettiCSS)</style>
        </head>
        <body class="invitation">
          <div class="confetti" aria-hidden="true">
            <i style="--x: 3%; background: #9333ea; --duration: 13s; --delay: -0.4s; --drift: 28px; --spin: 420deg; --rest: 12vh;"></i>
            <i style="--x: 8%; background: #ff007f; --duration: 15.5s; --delay: -6.1s; --drift: -22px; --spin: -340deg; --rest: 58vh;"></i>
            <i style="--x: 12%; background: #2563eb; --duration: 12s; --delay: -9.3s; --drift: 34px; --spin: 520deg; --rest: 34vh; width: 7px; height: 7px; border-radius: 999px;"></i>
            <i style="--x: 17%; background: #fbbf24; --duration: 14.6s; --delay: -2.8s; --drift: -30px; --spin: 380deg; --rest: 76vh;"></i>
            <i style="--x: 21%; background: #ff007f; --duration: 12.8s; --delay: -11.2s; --drift: 18px; --spin: -460deg; --rest: 22vh; width: 9px; height: 9px;"></i>
            <i style="--x: 26%; background: #9333ea; --duration: 16s; --delay: -4.5s; --drift: -24px; --spin: 340deg; --rest: 64vh;"></i>
            <i style="--x: 30%; background: #2563eb; --duration: 13.7s; --delay: -8.4s; --drift: 30px; --spin: 500deg; --rest: 44vh;"></i>
            <i style="--x: 35%; background: #fbbf24; --duration: 11.6s; --delay: -1.7s; --drift: -16px; --spin: -400deg; --rest: 8vh; width: 7px; height: 7px; border-radius: 999px;"></i>
            <i style="--x: 39%; background: #ff007f; --duration: 15.2s; --delay: -10.4s; --drift: 24px; --spin: 360deg; --rest: 82vh;"></i>
            <i style="--x: 44%; background: #9333ea; --duration: 12.9s; --delay: -5.6s; --drift: -32px; --spin: -520deg; --rest: 28vh; width: 9px; height: 9px;"></i>
            <i style="--x: 48%; background: #2563eb; --duration: 14.9s; --delay: -2.2s; --drift: 20px; --spin: 440deg; --rest: 52vh;"></i>
            <i style="--x: 53%; background: #fbbf24; --duration: 13.9s; --delay: -12.4s; --drift: -22px; --spin: 300deg; --rest: 70vh;"></i>
            <i style="--x: 57%; background: #9333ea; --duration: 12.4s; --delay: -7.3s; --drift: 26px; --spin: -380deg; --rest: 16vh;"></i>
            <i style="--x: 62%; background: #ff007f; --duration: 15.8s; --delay: -3.6s; --drift: -28px; --spin: 460deg; --rest: 88vh; width: 7px; height: 7px; border-radius: 999px;"></i>
            <i style="--x: 66%; background: #2563eb; --duration: 13.3s; --delay: -9.9s; --drift: 16px; --spin: 340deg; --rest: 38vh;"></i>
            <i style="--x: 71%; background: #fbbf24; --duration: 14.2s; --delay: -0.9s; --drift: -20px; --spin: -440deg; --rest: 62vh; width: 9px; height: 9px;"></i>
            <i style="--x: 75%; background: #ff007f; --duration: 12.2s; --delay: -6.8s; --drift: 32px; --spin: 400deg; --rest: 26vh;"></i>
            <i style="--x: 80%; background: #9333ea; --duration: 16.4s; --delay: -11.8s; --drift: -18px; --spin: 520deg; --rest: 74vh;"></i>
            <i style="--x: 84%; background: #2563eb; --duration: 13.5s; --delay: -4.1s; --drift: 22px; --spin: -360deg; --rest: 48vh; width: 7px; height: 7px; border-radius: 999px;"></i>
            <i style="--x: 89%; background: #fbbf24; --duration: 15s; --delay: -8.9s; --drift: -26px; --spin: 380deg; --rest: 14vh;"></i>
            <i style="--x: 93%; background: #ff007f; --duration: 12.6s; --delay: -2.5s; --drift: 18px; --spin: -420deg; --rest: 66vh;"></i>
            <i style="--x: 97%; background: #9333ea; --duration: 14.4s; --delay: -13.1s; --drift: -30px; --spin: 340deg; --rest: 40vh; width: 9px; height: 9px;"></i>
            <i style="--x: 1%; background: #fbbf24; --duration: 14.1s; --delay: -7.7s; --drift: 20px; --spin: -380deg; --rest: 86vh;"></i>
            <i style="--x: 5%; background: #2563eb; --duration: 12.3s; --delay: -3.2s; --drift: -18px; --spin: 460deg; --rest: 30vh; width: 7px; height: 7px; border-radius: 999px;"></i>
            <i style="--x: 10%; background: #9333ea; --duration: 15.7s; --delay: -12.9s; --drift: 26px; --spin: 320deg; --rest: 68vh;"></i>
            <i style="--x: 14%; background: #ff007f; --duration: 13.1s; --delay: -5.1s; --drift: -28px; --spin: -500deg; --rest: 6vh; width: 9px; height: 9px;"></i>
            <i style="--x: 19%; background: #2563eb; --duration: 14.8s; --delay: -10.1s; --drift: 16px; --spin: 420deg; --rest: 50vh;"></i>
            <i style="--x: 24%; background: #fbbf24; --duration: 11.9s; --delay: -0.6s; --drift: -22px; --spin: 360deg; --rest: 20vh; width: 7px; height: 7px; border-radius: 999px;"></i>
            <i style="--x: 33%; background: #ff007f; --duration: 16.2s; --delay: -6.5s; --drift: 30px; --spin: -340deg; --rest: 60vh;"></i>
            <i style="--x: 67%; background: #9333ea; --duration: 12.7s; --delay: -1.3s; --drift: -24px; --spin: 480deg; --rest: 78vh; width: 9px; height: 9px;"></i>
            <i style="--x: 73%; background: #2563eb; --duration: 15.4s; --delay: -11.5s; --drift: 22px; --spin: 340deg; --rest: 10vh;"></i>
            <i style="--x: 78%; background: #fbbf24; --duration: 13.6s; --delay: -4.8s; --drift: -16px; --spin: -420deg; --rest: 56vh; width: 7px; height: 7px; border-radius: 999px;"></i>
            <i style="--x: 82%; background: #ff007f; --duration: 14.7s; --delay: -9.4s; --drift: 28px; --spin: 400deg; --rest: 32vh;"></i>
            <i style="--x: 87%; background: #9333ea; --duration: 12.1s; --delay: -2.9s; --drift: -30px; --spin: 520deg; --rest: 84vh;"></i>
            <i style="--x: 91%; background: #2563eb; --duration: 15.9s; --delay: -13.6s; --drift: 18px; --spin: -360deg; --rest: 46vh; width: 9px; height: 9px;"></i>
            <i style="--x: 95%; background: #fbbf24; --duration: 13.2s; --delay: -6.0s; --drift: -20px; --spin: 440deg; --rest: 18vh;"></i>
          </div>
          <main>
            <section class="invite">
              \(invitationIcon)
              <p class="invite-label">You’re invited</p>
              <h1>Connect to SwiftMiner</h1>
              <p class="invite-copy">Your host’s Mac can earn Twitch&nbsp;Drops for you while you’re away.</p>
              <div class="onboarding-actions"><a class="btn-primary" href="/login/twitch?invite=\(code)">\(twitchMark)Sign in with Twitch</a></div>
              <p class="invite-hint">Single use · Valid for 30 minutes</p>
              \(invitationNote)
            </section>
          </main>
        </body>
        </html>
        """
    }

    private static let loginTaglines = [
        "Twitch Drops... now hands-free",
        "Drops handled. Tabs optional.",
        "Quietly keeping an eye on Drops.",
        "Less babysitting, more claiming.",
        "Your Drops desk, minus the desk.",
        "Campaigns tracked without the tab juggling.",
        "Drop watch, minus the watch duty.",
        "Keeping the Drops queue moving.",
        "Press F to pay respects to missed Drops.",
        "A tiny control room for Twitch Drops.",
        "Twitch Drops, handled in the background"
    ]

    /// Sign-in chooser. Renders a button per enabled provider, plus a local
    /// username/password form when local sign-in is available on this request.
    /// `discordSSOURL` is SwiftBot's companion-SSO entry point (Discord
    /// sign-in brokered by the paired SwiftBot).
    static func loginPage(
        discordSSOURL: String?,
        twitch: Bool,
        local: Bool,
        appIcon: Bool = false,
        accountRemoved: Bool = false
    ) -> String {
        // Prefer the bundled artwork (mode-specific shadows baked in, picked by
        // prefers-color-scheme); fall back to the drawn gem mark.
        let logoBlock = appIcon
            ? """
            <picture>
              <source srcset="/app/logo-light.png?v=\(assetVersion)" media="(prefers-color-scheme: light)">
              <img class="logo-img" src="/app/logo-dark.png?v=\(assetVersion)" alt="" width="76" height="76">
            </picture>
            """
            : #"<div class="logo">\#(gemMark)</div>"#
        var blocks = ""
        if twitch {
            blocks += #"<a class="btn twitch" href="/login/twitch">\#(twitchMark)Sign in with Twitch</a>"#
        }
        if let discordSSOURL {
            let href = discordSSOURL
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            let label = accountRemoved ? "Add a Twitch account" : "Sign in with Discord"
            blocks += #"<a class="btn discord" href="\#(href)">\#(discordMark)\#(label)</a>"#
        }
        if local {
            if !blocks.isEmpty { blocks += #"<div class="divider"><span></span>or<span></span></div>"# }
            blocks += """
            <form class="local" method="POST" action="/login/local">
              <label for="local-user">Username</label>
              <input id="local-user" name="username" autocomplete="username" required autocapitalize="off" autocorrect="off">
              <label for="local-password">Password</label>
              <input id="local-password" name="password" type="password" autocomplete="current-password" required>
              <button class="btn local-btn" type="submit">Sign in locally</button>
            </form>
            """
        }
        if blocks.isEmpty {
            blocks = accountRemoved
                ? #"<p class="hint">Ask the SwiftMiner host to add this Twitch account again.</p>"#
                : #"<p class="hint">No sign-in methods are configured yet. Ask the host to finish setup in SwiftMiner's Web settings.</p>"#
        }
        let title = accountRemoved ? "Account removed" : "SwiftMiner"
        let subtitle = accountRemoved
            ? "Your miner was removed and its Twitch authorization was revoked."
            : local && discordSSOURL == nil && !twitch
            ? "Sign in locally with your host account"
            : twitch ? "Sign in to manage your miner. New here? Open your host’s invitation." : "Sign in to manage your miner"
        let tagline = loginTaglines.randomElement() ?? "Twitch Drops, handled in the background"
        let saluteEasterEgg = tagline == "Press F to pay respects to missed Drops."
        return """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1"><link rel="icon" type="image/png" href="/app/logo-dark.png?v=\(assetVersion)"><link rel="apple-touch-icon" href="/app/logo-dark.png?v=\(assetVersion)"><title>Sign in · SwiftMiner</title>
        <style>
          :root {
            --bg-a: #0a0a0a; --bg-b: #121212; --bg-c: #1a1a1a;
            --text: rgba(255,255,255,0.94); --muted: rgba(255,255,255,0.62);
            --glass-top: rgba(255,255,255,0.08); --glass-bottom: rgba(255,255,255,0.03);
            --glass-stroke: rgba(255,255,255,0.10);
            --field: rgba(255,255,255,0.06); --field-stroke: rgba(255,255,255,0.12);
            --blue-a: #c5aaff; --blue-c: #1669dd;
          }
          * { box-sizing: border-box; }
          html {
            min-height: 100%;
            background: \(sky);
          }
          body {
            margin: 0; min-height: 100vh; min-height: 100svh; min-height: 100dvh;
            display: grid; place-items: center;
            padding: max(1rem, env(safe-area-inset-top)) max(1rem, env(safe-area-inset-right)) max(1rem, env(safe-area-inset-bottom)) max(1rem, env(safe-area-inset-left));
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", system-ui, sans-serif;
            color: var(--text);
            background: \(sky);
            color-scheme: dark; -webkit-font-smoothing: antialiased;
            background-attachment: fixed;
            position: relative; overflow-x: hidden;
          }
          #nebula-canvas {
            opacity: .24;
            position: fixed;
            top: 0; left: 0; width: 100%; height: 100%;
            z-index: 0;
            pointer-events: none;
          }
          .salute-layer {
            position: fixed; inset: 0; overflow: hidden;
            z-index: 0; pointer-events: none;
          }
          .salute {
            position: absolute; bottom: clamp(7rem, 18vh, 12rem);
            font-size: clamp(24px, 4.8vw, 46px); line-height: 1;
            opacity: 0;
            filter: drop-shadow(0 8px 18px rgba(0, 0, 0, 0.35));
            transform: translate3d(0, 42px, 0) scale(0.72) rotate(calc(var(--spin, 0deg) * -1));
            animation: salute-rise 3.8s cubic-bezier(0.16, 1, 0.3, 1) forwards;
            will-change: transform, opacity;
          }
          @media (prefers-reduced-motion: reduce) {
            .salute { animation: none; opacity: 0.9; transform: none; }
          }
          @keyframes salute-rise {
            0% { opacity: 0; transform: translate3d(0, 42px, 0) scale(0.72) rotate(calc(var(--spin, 0deg) * -1)); }
            12% { opacity: 0.95; }
            78% { opacity: 0.9; }
            100% { opacity: 0; transform: translate3d(var(--drift, 0), calc(var(--rise, 320px) * -1), 0) scale(var(--scale, 1)) rotate(var(--spin, 0deg)); }
          }
          .card {
            width: min(412px, 100%); padding: 32px; border-radius: 28px; text-align: center;
            background: linear-gradient(145deg, #292639ed, #191926f0);
            border: 1px solid #ffffff2e;
            box-shadow: 0 22px 68px rgba(9, 6, 20, 0.28), inset 0 1px 0 rgba(255, 255, 255, 0.1);
            backdrop-filter: blur(28px) saturate(1.6);
            -webkit-backdrop-filter: blur(28px) saturate(1.6);
            position: relative;
            z-index: 1;
          }
          .logo {
            width: 56px; height: 56px; margin: 0 auto 14px; border-radius: 15px;
            background: linear-gradient(135deg, #a78ff2, #6c52d9);
            box-shadow: 0 10px 24px rgba(124,92,230,0.45);
            display: grid; place-items: center;
          }
          .logo svg { width: 42px; height: 42px; }
          /* Shadow/glow is baked into the bundled PNGs per color scheme. */
          .logo-img { display: block; width: 76px; height: 76px; margin: 0 auto 10px; }
          h1 { margin: 0 0 4px; font-size: 28px; letter-spacing: -0.03em; font-weight: 700; }
          .sub { line-height: 1.5; margin: 6px 0 24px; font-size: 14px; color: var(--muted); }
          .stack { display: flex; flex-direction: column; gap: 12px; }
          .btn {
            display: flex; align-items: center; justify-content: center; gap: 10px;
            width: 100%; padding: 12px 16px; border-radius: 13px; border: none; cursor: pointer;
            font: inherit; font-size: 15px; font-weight: 550; min-height: 46px; color: #fff; text-decoration: none;
            transition: transform 0.15s ease, box-shadow 0.15s ease, filter 0.15s ease;
          }
          .btn:hover { filter: brightness(1.07); }
          .btn:active { filter: brightness(0.96); }
          .mark { width: 19px; height: 19px; flex: none; }
          .discord { background: #ffffff0d; border: 1px solid #ffffff1a; }
          .discord .mark { color: #aaaaff; }
          .twitch  { background: #8040dc; box-shadow: 0 6px 15px #713dd52e; }
          .local-btn {
            background: linear-gradient(180deg, var(--glass-top), var(--glass-bottom));
            border: 1px solid var(--glass-stroke); color: var(--text);
          }
          .divider {
            display: flex; align-items: center; gap: 14px; margin: 6px 0;
            color: var(--muted); font-size: 12px; font-weight: 600;
            text-transform: uppercase; letter-spacing: 0.14em;
          }
          .divider span { flex: 1; height: 1px; background: var(--glass-stroke); }
          .local { display: flex; flex-direction: column; gap: 10px; }
          .local label { text-align: left; font-size: 14px; font-weight: 600; }
          .local input {
            width: 100%; padding: 12px 14px; border-radius: 13px; font: inherit; font-size: 16px;
            color: var(--text); background: var(--field); border: 1px solid var(--field-stroke);
            outline: none; transition: border-color 0.15s ease, box-shadow 0.15s ease;
          }
          .local input::placeholder { color: var(--muted); }
          .local input:focus { border-color: var(--blue-a); box-shadow: 0 0 0 3px #ac82ff33; }
          .hint { margin: 0; font-size: 13px; line-height: 1.5; color: var(--muted); }
          .foot { margin-top: 22px; font-size: 13px; color: var(--muted); }
          @media (max-height: 620px) {
            body { align-content: center; }
            .card { padding: 24px; border-radius: 24px; }
            .logo-img { width: 64px; height: 64px; }
            .logo { width: 52px; height: 52px; }
            h1 { font-size: 26px; }
            .sub { margin-bottom: 18px; }
            .foot { margin-top: 16px; }
          }
        </style></head>
        <body data-salute-easter-egg="\(saluteEasterEgg ? "true" : "false")">
          <canvas id="nebula-canvas"></canvas>
          <div class="salute-layer" aria-hidden="true"></div>
          <main class="card">
            \(logoBlock)
            <h1>\(title)</h1>
            <p class="sub">\(subtitle)</p>
            <div class="stack">\(blocks)</div>
            <p class="foot">\(tagline)</p>
          </main>
          <script src="/app/login.js?v=\(assetVersion)"></script>
        </body></html>
        """
    }

    /// A standalone status page (used for OAuth error/landing messages),
    /// styled to match the login card.
    static func message(_ text: String, linkToLogin: Bool = false) -> String {
        statusMessage(title: "SwiftMiner", text: text, linkText: linkToLogin ? "Try again" : nil, linkURL: "/login")
    }

    static func statusMessage(title: String, text: String, linkText: String? = nil, linkURL: String = "/login") -> String {
        let safeTitle = title.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let safeText = text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let safeURL = linkURL.replacingOccurrences(of: "\"", with: "&quot;")
        let safeLinkText = linkText.map {
            $0.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        let link = safeLinkText.map { #"<a class="again" href="\#(safeURL)">\#($0)</a>"# } ?? ""
        return statusPage(title: safeTitle, text: safeText, link: link)
    }

    private static func statusPage(title: String, text: String, link: String) -> String {
        return """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1"><link rel="icon" type="image/png" href="/app/logo-dark.png?v=\(assetVersion)"><link rel="apple-touch-icon" href="/app/logo-dark.png?v=\(assetVersion)"><title>\(title) · SwiftMiner</title>
        <style>
          :root {
            --bg-a: #0a0a0a; --bg-b: #121212; --bg-c: #1a1a1a;
            --text: rgba(255,255,255,0.94); --muted: rgba(255,255,255,0.62);
            --glass-top: rgba(255,255,255,0.08); --glass-bottom: rgba(255,255,255,0.03);
            --glass-stroke: rgba(255,255,255,0.10);
          }
          html {
            min-height: 100%;
            background: \(sky);
          }
          body {
            margin: 0; min-height: 100vh; min-height: 100svh; min-height: 100dvh;
            display: grid; place-items: center;
            padding: max(1rem, env(safe-area-inset-top)) max(1rem, env(safe-area-inset-right)) max(1rem, env(safe-area-inset-bottom)) max(1rem, env(safe-area-inset-left));
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", system-ui, sans-serif;
            color: var(--text);
            background: \(sky);
            color-scheme: dark; -webkit-font-smoothing: antialiased;
            background-attachment: fixed;
            position: relative; overflow-x: hidden;
          }
          #nebula-canvas {
            opacity: .24;
            position: fixed;
            top: 0; left: 0; width: 100%; height: 100%;
            z-index: 0;
            pointer-events: none;
          }
          .card {
            width: min(412px, 100%); padding: 32px; border-radius: 28px; text-align: center;
            background: linear-gradient(145deg, #292639ed, #191926f0);
            border: 1px solid #ffffff2e;
            box-shadow: 0 22px 68px rgba(9, 6, 20, 0.28), inset 0 1px 0 rgba(255, 255, 255, 0.1);
            backdrop-filter: blur(28px) saturate(1.6);
            -webkit-backdrop-filter: blur(28px) saturate(1.6);
            position: relative;
            z-index: 1;
          }
          h1 { margin: 0 0 8px; font-size: 24px; letter-spacing: -0.03em; }
          p { margin: 0; font-size: 14px; line-height: 1.5; color: var(--muted); }
          .again {
            display: inline-block; margin-top: 20px; padding: 11px 22px; border-radius: 13px;
            background: linear-gradient(135deg, #56bcff, #1669dd); color: #fff;
            font-weight: 600; font-size: 14px; text-decoration: none;
            box-shadow: 0 8px 20px rgba(32,140,255,0.35);
          }
        </style></head>
        <body>
          <canvas id="nebula-canvas"></canvas>
          <main class="card"><h1>\(title)</h1><p>\(text)</p>\(link)</main>
          <script src="/app/login.js?v=\(assetVersion)"></script>
        </body></html>
        """
    }
}
