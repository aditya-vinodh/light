<script>
  import { hashString, resolveAvatar } from '../lib/avatars.js';

  let {
    avatar = '',
    seed = 'main',
    size = 24,
    working = false,
    animate = true,
  } = $props();

  const uid = `la-${Math.random().toString(36).slice(2, 9)}`;

  let resolved = $derived(resolveAvatar(avatar, seed));
  let hash = $derived(hashString(seed));
  let blinkDelay = $derived(-((hash % 47) / 10));
  let glanceDelay = $derived(-(((hash >> 5) % 61) / 10));
  let pulseDelay = $derived(-(((hash >> 9) % 37) / 10));
</script>

{#if resolved.kind === 'image'}
  <span
    class="avatar-img-frame"
    class:working={working && animate}
    style={`width:${size}px;height:${size}px;`}
    aria-hidden="true"
  >
    <img src={resolved.src} alt="" class="avatar-img" />
    {#if working && animate}
      <svg class="avatar-img-laptop" viewBox="0 0 20 14" fill="none" aria-hidden="true">
        <rect x="2.5" y="1.5" width="15" height="9.5" rx="2" fill="#CBD5E1" stroke="#475569" stroke-width="1" />
        <circle cx="10" cy="6.2" r="1.3" fill="#FFFFFF" />
        <rect x="1" y="10.8" width="18" height="2" rx="1" fill="#94A3B8" />
      </svg>
    {/if}
  </span>
{:else}
  {@const s = resolved.shape}
  {@const c = resolved.color}
  <svg
    class="avatar-svg"
    class:animate={animate}
    class:working={working && animate}
    width={size}
    height={size}
    viewBox="0 0 32 32"
    fill="none"
    style={`--blink-delay:${blinkDelay}s;--glance-delay:${glanceDelay}s;--pulse-delay:${pulseDelay}s;--eye-y:${s.eyeY}px;`}
    aria-hidden="true"
  >
    <defs>
      <!-- Soft matte 3D diffuse body shading (velvety top-left light to gentle deep base) -->
      <radialGradient id={`${uid}-body`} cx="36%" cy="28%" r="78%">
        <stop offset="0%" stop-color={c.caustic} />
        <stop offset="46%" stop-color={c.mid} />
        <stop offset="100%" stop-color={c.deep} />
      </radialGradient>

      <!-- Broad velvety top-left diffuse lift (no harsh glossy streak) -->
      <radialGradient id={`${uid}-diffuse`} cx="36%" cy="26%" r="54%">
        <stop offset="0%" stop-color={c.core} stop-opacity="0.32" />
        <stop offset="62%" stop-color={c.core} stop-opacity="0.08" />
        <stop offset="100%" stop-color={c.mid} stop-opacity="0" />
      </radialGradient>

      <!-- Subtle soft lower ambient bounce for sculptural 3D volume -->
      <radialGradient id={`${uid}-bounce`} cx="66%" cy="88%" r="46%">
        <stop offset="0%" stop-color={c.caustic} stop-opacity="0.28" />
        <stop offset="65%" stop-color={c.caustic} stop-opacity="0.06" />
        <stop offset="100%" stop-color={c.caustic} stop-opacity="0" />
      </radialGradient>

      <!-- Subtle matte bevel rim -->
      <linearGradient id={`${uid}-rim`} x1="15%" y1="5%" x2="85%" y2="95%">
        <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.22" />
        <stop offset="55%" stop-color="#FFFFFF" stop-opacity="0.04" />
        <stop offset="100%" stop-color={c.deep} stop-opacity="0.32" />
      </linearGradient>

      <!-- Upward cool screen light reflected onto character while working -->
      <radialGradient id={`${uid}-screen-light`} cx="50%" cy="82%" r="55%">
        <stop offset="0%" stop-color="#BAE6FD" stop-opacity="0.52" />
        <stop offset="60%" stop-color="#60A5FA" stop-opacity="0.16" />
        <stop offset="100%" stop-color="#60A5FA" stop-opacity="0" />
      </radialGradient>

      <!-- Matte brushed-aluminum miniature laptop lid -->
      <linearGradient id={`${uid}-laptop-lid`} x1="18%" y1="0%" x2="82%" y2="100%">
        <stop offset="0%" stop-color="#F1F5F9" />
        <stop offset="52%" stop-color="#CBD5E1" />
        <stop offset="100%" stop-color="#94A3B8" />
      </linearGradient>

      <clipPath id={`${uid}-clip`}>
        <path d={s.path} />
      </clipPath>
    </defs>

    <g class="avatar-body">
      <!-- Soft matte 3D body -->
      <path d={s.path} fill={`url(#${uid}-body)`} />

      <!-- Soft diffuse 3D lighting layers clipped cleanly to the silhouette -->
      <g clip-path={`url(#${uid}-clip)`}>
        <circle class="avatar-core-glow" cx="14" cy="12" r="12" fill={`url(#${uid}-diffuse)`} />
        <rect x="0" y="0" width="32" height="32" fill={`url(#${uid}-bounce)`} />
        {#if working && animate}
          <rect class="avatar-screen-reflect" x="0" y="0" width="32" height="32" fill={`url(#${uid}-screen-light)`} />
        {/if}
      </g>

      <!-- Whisper-soft edge definition -->
      <path d={s.path} stroke={`url(#${uid}-rim)`} stroke-width="0.85" />

      <!-- Expressive eyes with gentle catchlights -->
      <g class="avatar-glance">
        <g class="avatar-blink">
          <circle cx={16 - s.eyeSpread} cy={s.eyeY} r="2.15" fill={c.eye} />
          <circle cx={16 + s.eyeSpread} cy={s.eyeY} r="2.15" fill={c.eye} />
          <circle cx={16 - s.eyeSpread - 0.62} cy={s.eyeY - 0.68} r="0.65" fill="#FFFFFF" fill-opacity="0.72" />
          <circle cx={16 + s.eyeSpread - 0.62} cy={s.eyeY - 0.68} r="0.65" fill="#FFFFFF" fill-opacity="0.72" />
        </g>
      </g>
    </g>

    {#if working && animate}
      <g class="avatar-laptop">
        <!-- Soft grounding shadow under laptop -->
        <ellipse cx="16" cy="31.5" rx="11.6" ry="1.35" fill="#0F172A" fill-opacity="0.2" />
        <!-- Subtle screen light spilling over the top bezel -->
        <rect class="avatar-screen-spill" x="6.8" y="16.4" width="18.4" height="2.8" rx="1.4" fill="#93C5FD" />
        <!-- Sculptural miniature aluminum laptop lid -->
        <rect
          x="4.8"
          y="17.8"
          width="22.4"
          height="11.6"
          rx="2.5"
          fill={`url(#${uid}-laptop-lid)`}
          stroke="#475569"
          stroke-opacity="0.48"
          stroke-width="0.8"
        />
        <!-- Soft top highlight edge -->
        <line x1="7.4" y1="18.8" x2="24.6" y2="18.8" stroke="#FFFFFF" stroke-opacity="0.74" stroke-width="0.75" stroke-linecap="round" />
        <!-- Glowing lid emblem -->
        <circle class="avatar-lid-dot" cx="16" cy="23.6" r="1.55" fill="#FFFFFF" />
        <!-- Sleek laptop base lip -->
        <rect
          x="2.8"
          y="29.0"
          width="26.4"
          height="2.2"
          rx="1.1"
          fill="#94A3B8"
          stroke="#475569"
          stroke-opacity="0.42"
          stroke-width="0.65"
        />
      </g>
    {/if}
  </svg>
{/if}

<style>
  .avatar-svg {
    display: block;
    flex-shrink: 0;
    overflow: visible;
  }

  .avatar-body {
    transform-origin: 16px 16px;
  }

  .avatar-core-glow {
    transform-origin: 14px 12px;
  }

  .avatar-blink {
    transform-origin: 16px var(--eye-y, 16px);
  }

  .avatar-svg.animate .avatar-blink {
    animation: avatar-blink 5.4s ease-in-out infinite;
    animation-delay: var(--blink-delay, 0s);
  }

  .avatar-svg.animate .avatar-glance {
    animation: avatar-glance 8.6s ease-in-out infinite;
    animation-delay: var(--glance-delay, 0s);
  }

  .avatar-svg.animate .avatar-core-glow {
    animation: avatar-breathe 4.4s ease-in-out infinite;
    animation-delay: var(--pulse-delay, 0s);
  }

  .avatar-svg.working .avatar-body {
    animation: avatar-work-bob 1.5s ease-in-out infinite;
  }

  .avatar-svg.working .avatar-core-glow {
    animation: avatar-breathe-live 1.6s ease-in-out infinite;
  }

  .avatar-svg.working .avatar-glance {
    animation: avatar-scan-screen 2.2s ease-in-out infinite;
  }

  .avatar-svg.working .avatar-blink {
    animation: avatar-blink 3.4s ease-in-out infinite;
  }

  .avatar-laptop {
    transform-origin: 16px 26px;
    animation:
      avatar-laptop-in 220ms cubic-bezier(0.22, 1, 0.36, 1) both,
      avatar-laptop-tap 0.75s ease-in-out 220ms infinite;
  }

  .avatar-screen-reflect,
  .avatar-screen-spill {
    animation: avatar-screen-pulse 1.6s ease-in-out infinite;
  }

  .avatar-lid-dot {
    animation: avatar-lid-pulse 1.6s ease-in-out infinite;
  }

  .avatar-img-frame {
    position: relative;
    display: inline-flex;
    flex-shrink: 0;
    border-radius: 32%;
    overflow: hidden;
    background: var(--bg-surface-muted);
  }

  @supports (corner-shape: squircle) {
    .avatar-img-frame {
      corner-shape: squircle;
      border-radius: 50%;
    }
  }

  .avatar-img {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
  }

  .avatar-img-frame.working {
    animation: avatar-work-bob 1.5s ease-in-out infinite;
    box-shadow: 0 0 0 1.5px var(--accent);
  }

  .avatar-img-laptop {
    position: absolute;
    left: 50%;
    bottom: -1px;
    width: 82%;
    height: auto;
    transform: translateX(-50%);
    pointer-events: none;
    filter: drop-shadow(0 1px 2px rgba(0, 0, 0, 0.25));
  }

  @keyframes avatar-breathe {
    0%,
    100% {
      opacity: 0.7;
      transform: scale(0.96);
    }
    50% {
      opacity: 1;
      transform: scale(1.06);
    }
  }

  @keyframes avatar-breathe-live {
    0%,
    100% {
      opacity: 0.65;
      transform: scale(0.92);
    }
    50% {
      opacity: 1;
      transform: scale(1.18);
    }
  }

  @keyframes avatar-blink {
    0%,
    92%,
    100% {
      transform: scaleY(1);
    }
    96% {
      transform: scaleY(0.08);
    }
  }

  @keyframes avatar-glance {
    0%,
    38%,
    62%,
    100% {
      transform: translate(0, 0);
    }
    45%,
    55% {
      transform: translate(1.4px, -0.35px);
    }
    74%,
    84% {
      transform: translate(-1.3px, 0.25px);
    }
  }

  @keyframes avatar-work-bob {
    0%,
    100% {
      transform: translateY(-3.4px) scale(0.9) rotate(-1.2deg);
    }
    25% {
      transform: translateY(-4px) scale(0.9) rotate(0.4deg);
    }
    50% {
      transform: translateY(-3.2px) scale(0.9) rotate(1.4deg);
    }
    75% {
      transform: translateY(-3.8px) scale(0.9) rotate(-0.4deg);
    }
  }

  @keyframes avatar-scan-screen {
    0%,
    100% {
      transform: translate(-1.1px, 1.1px);
    }
    30% {
      transform: translate(1.2px, 1.05px);
    }
    55% {
      transform: translate(-0.8px, 1.25px);
    }
    80% {
      transform: translate(0.9px, 1.15px);
    }
  }

  @keyframes avatar-laptop-in {
    0% {
      opacity: 0;
      transform: translateY(4px) scale(0.82);
    }
    100% {
      opacity: 1;
      transform: translateY(0) scale(1);
    }
  }

  @keyframes avatar-laptop-tap {
    0%,
    100% {
      transform: translateY(0);
    }
    35% {
      transform: translateY(0.35px);
    }
    70% {
      transform: translateY(-0.2px);
    }
  }

  @keyframes avatar-screen-pulse {
    0%,
    100% {
      opacity: 0.42;
    }
    50% {
      opacity: 0.92;
    }
  }

  @keyframes avatar-lid-pulse {
    0%,
    100% {
      opacity: 0.72;
    }
    50% {
      opacity: 1;
    }
  }

  @media (prefers-reduced-motion: reduce) {
    .avatar-svg.animate .avatar-blink,
    .avatar-svg.animate .avatar-glance,
    .avatar-svg.animate .avatar-core-glow,
    .avatar-svg.working .avatar-body,
    .avatar-svg.working .avatar-core-glow,
    .avatar-svg.working .avatar-glance,
    .avatar-svg.working .avatar-blink,
    .avatar-laptop,
    .avatar-screen-reflect,
    .avatar-screen-spill,
    .avatar-lid-dot,
    .avatar-img-frame.working {
      animation: none;
    }

    .avatar-svg.working .avatar-body {
      transform: translateY(-2.4px) scale(0.93);
    }
  }
</style>
