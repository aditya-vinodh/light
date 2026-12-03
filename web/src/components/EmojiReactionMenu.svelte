<script>
  import { tick } from 'svelte';
  import { Popover } from 'bits-ui';
  import { EMOJI_CATEGORIES, ALL_EMOJIS } from '../lib/emojis.js';

  let {
    open = $bindable(false),
    align = 'start',
    pinnedEmojis = ['👍', '👎', '❤️', '😂', '🎉'],
    onReact,
    onPinEmoji,
    onOpenChange,
  } = $props();

  let expanded = $state(false);
  let query = $state('');
  let hovered = $state({ emoji: '😀', name: 'Grinning face' });
  let pinnedNotice = $state('');
  let noticeTimer = null;
  let searchEl = $state(null);

  let filteredGroups = $derived.by(() => {
    const q = query.trim().toLowerCase();
    if (!q) return EMOJI_CATEGORIES;
    const matches = ALL_EMOJIS.filter((item) => item.search.includes(q) || item.emoji === q);
    if (matches.length === 0) return [];
    return [
      {
        name: 'Results',
        items: matches.map((m) => [m.emoji, m.name]),
      },
    ];
  });

  function handleOpenChange(next) {
    open = next;
    if (!next) {
      expanded = false;
      query = '';
      pinnedNotice = '';
    }
    onOpenChange?.(next);
  }

  async function openFullPicker() {
    expanded = true;
    await tick();
    searchEl?.focus();
  }

  function pickEmoji(emoji) {
    handleOpenChange(false);
    onReact?.(emoji);
  }

  function handleRightClickPin(e, emoji, name) {
    e.preventDefault();
    onPinEmoji?.(emoji);
    hovered = { emoji, name };
    pinnedNotice = 'Pinned';
    if (noticeTimer) clearTimeout(noticeTimer);
    noticeTimer = setTimeout(() => {
      pinnedNotice = '';
      noticeTimer = null;
    }, 1200);
  }
</script>

<Popover.Root bind:open onOpenChange={handleOpenChange}>
  <Popover.Trigger
    type="button"
    class="msg-action-btn"
    data-active={open ? 'true' : undefined}
    aria-label="Add reaction"
    title="Add reaction"
  >
    <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <circle cx="12" cy="12" r="9.5" />
      <path d="M8.5 14.5s1.3 1.8 3.5 1.8 3.5-1.8 3.5-1.8" />
      <circle cx="9" cy="10" r="0.9" fill="currentColor" stroke="none" />
      <circle cx="15" cy="10" r="0.9" fill="currentColor" stroke="none" />
    </svg>
  </Popover.Trigger>

  <Popover.Portal>
    <Popover.Content
      class={expanded ? 'ui-emoji-picker' : 'ui-rx-pill'}
      side="bottom"
      {align}
      sideOffset={6}
      collisionPadding={12}
    >
      {#if !expanded}
        <div class="ui-rx-row" role="group" aria-label="Quick reactions">
          {#each pinnedEmojis as emoji (emoji)}
            <button
              type="button"
              class="ui-rx-btn"
              aria-label={`React with ${emoji}`}
              onclick={() => pickEmoji(emoji)}
            >
              {emoji}
            </button>
          {/each}
          <button
            type="button"
            class="ui-rx-btn ui-rx-more"
            aria-label="More emojis"
            title="More emojis"
            onclick={openFullPicker}
          >
            <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="M21 12a9 9 0 1 1-9-9" />
              <path d="M8.5 14.2s1.2 1.6 3.5 1.6 3.5-1.6 3.5-1.6" />
              <circle cx="9.2" cy="10.2" r="0.9" fill="currentColor" stroke="none" />
              <circle cx="14.8" cy="10.2" r="0.9" fill="currentColor" stroke="none" />
              <path d="M18 3v6M15 6h6" />
            </svg>
          </button>
        </div>
      {:else}
        <div class="ui-emoji-search-wrap">
          <svg class="ui-emoji-search-ico" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <circle cx="11" cy="11" r="7.5" />
            <path d="m20 20-3.8-3.8" />
          </svg>
          <input
            bind:this={searchEl}
            bind:value={query}
            type="text"
            class="ui-emoji-search"
            placeholder="Search emoji"
            aria-label="Search emoji"
          />
        </div>

        <div class="ui-emoji-scroll">
          {#if filteredGroups.length === 0}
            <div class="ui-emoji-empty">No emojis found</div>
          {:else}
            {#each filteredGroups as group (group.name)}
              <div class="ui-emoji-cat">{group.name}</div>
              <div class="ui-emoji-grid">
                {#each group.items as item (item[0] + item[1])}
                  <button
                    type="button"
                    class="ui-emoji-cell"
                    aria-label={item[1]}
                    onmouseenter={() => (hovered = { emoji: item[0], name: item[1] })}
                    onfocus={() => (hovered = { emoji: item[0], name: item[1] })}
                    onclick={() => pickEmoji(item[0])}
                    oncontextmenu={(e) => handleRightClickPin(e, item[0], item[1])}
                  >
                    {item[0]}
                  </button>
                {/each}
              </div>
            {/each}
          {/if}
        </div>

        <div class="ui-emoji-foot">
          <span class="ui-emoji-preview">
            <span class="ui-emoji-preview-glyph">{hovered.emoji}</span>
            <span class="ui-emoji-preview-name">{hovered.name}</span>
          </span>
          <span class="ui-emoji-hint">{pinnedNotice || 'Right-click to pin'}</span>
        </div>
      {/if}
    </Popover.Content>
  </Popover.Portal>
</Popover.Root>
