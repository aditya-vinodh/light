<script>
  let {
    card,
    shortcutsActive = false,
    onAnswer,
  } = $props();

  let picked = $state([]);
  let otherDraft = $state('');
  let submitting = $state(false);
  let otherInputEl = $state(null);

  let answered = $derived(card?.answer != null);
  let isMulti = $derived(Boolean(card?.multi_select));
  let allowOther = $derived(card?.allow_other !== false);
  let options = $derived(Array.isArray(card?.options) ? card.options : []);

  let selectedSet = $derived.by(() => {
    if (answered) {
      return new Set(card.answer.selected || []);
    }
    return new Set(picked);
  });

  let hasOtherSelected = $derived(
    answered
      ? Boolean(card.answer.other_text && card.answer.other_text.trim().length > 0)
      : otherDraft.trim().length > 0,
  );

  let canSubmitMulti = $derived(
    !answered && !submitting && (picked.length > 0 || otherDraft.trim().length > 0),
  );

  function letterFor(index) {
    return String.fromCharCode(65 + Math.min(index, 25));
  }

  async function submitChoice(selectedList, otherText = '') {
    if (answered || submitting) return;
    const cleanOther = otherText.trim();
    if (selectedList.length === 0 && !cleanOther) return;
    submitting = true;
    try {
      await onAnswer?.(selectedList, cleanOther);
    } finally {
      submitting = false;
    }
  }

  function handleOptionClick(opt) {
    if (answered || submitting) return;
    if (!isMulti) {
      submitChoice([opt], '');
      return;
    }
    if (picked.includes(opt)) {
      picked = picked.filter((x) => x !== opt);
    } else {
      picked = [...picked, opt];
    }
  }

  function handleOtherKeydown(e) {
    if (e.isComposing || e.keyCode === 229) return;
    if (e.key === 'Enter') {
      e.preventDefault();
      if (!isMulti) {
        if (otherDraft.trim()) {
          submitChoice([], otherDraft);
        }
      } else if (canSubmitMulti) {
        submitChoice(picked, otherDraft);
      }
    }
  }

  function handleMultiDone() {
    if (!canSubmitMulti) return;
    submitChoice(picked, otherDraft);
  }

  $effect(() => {
    if (!shortcutsActive || answered) return;
    const onKey = (e) => {
      if (e.metaKey || e.ctrlKey || e.altKey) return;
      const active = document.activeElement;
      if (
        active &&
        (active.tagName === 'INPUT' ||
          active.tagName === 'TEXTAREA' ||
          active.isContentEditable)
      ) {
        return;
      }
      const key = e.key.toUpperCase();
      if (key.length !== 1 || key < 'A' || key > 'Z') return;
      const idx = key.charCodeAt(0) - 65;
      if (idx < options.length) {
        e.preventDefault();
        handleOptionClick(options[idx]);
      } else if (allowOther && idx === options.length) {
        e.preventDefault();
        otherInputEl?.focus();
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  });
</script>

<div class="card-surface q-card" class:answered>
  <div class="q-head">
    <h3 class="q-title">{card.question}</h3>
    {#if isMulti && !answered}
      <p class="q-sub">Select all that apply</p>
    {/if}
  </div>

  <div class="q-list" role={isMulti ? 'group' : 'radiogroup'} aria-label={card.question}>
    {#each options as opt, idx (`${idx}-${opt}`)}
      {@const isSelected = selectedSet.has(opt)}
      <button
        type="button"
        class="q-opt"
        data-selected={isSelected ? 'true' : 'false'}
        disabled={answered || submitting}
        onclick={() => handleOptionClick(opt)}
      >
        <span class="q-key" aria-hidden="true">{letterFor(idx)}</span>
        <span class="q-opt-label">{opt}</span>
      </button>
    {/each}

    {#if allowOther && (!answered || hasOtherSelected)}
      <div
        class="q-opt q-other-row"
        data-selected={hasOtherSelected ? 'true' : 'false'}
        role="presentation"
        onclick={() => !answered && otherInputEl?.focus()}
      >
        <span class="q-key" aria-hidden="true">{letterFor(options.length)}</span>
        {#if answered}
          <span class="q-opt-label">{card.answer.other_text}</span>
        {:else}
          <input
            bind:this={otherInputEl}
            bind:value={otherDraft}
            type="text"
            class="q-other-input"
            placeholder="Something else..."
            aria-label="Something else"
            disabled={submitting}
            onkeydown={handleOtherKeydown}
          />
        {/if}
      </div>
    {/if}
  </div>

  {#if isMulti && !answered}
    <div class="q-footer">
      <button
        type="button"
        class="pill-primary q-done-btn"
        disabled={!canSubmitMulti}
        onclick={handleMultiDone}
      >
        Done
      </button>
    </div>
  {/if}
</div>

<style>
  .q-card {
    width: 100%;
    max-width: 480px;
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  .q-head {
    padding: 0 8px;
    display: flex;
    flex-direction: column;
    gap: 3px;
  }

  .q-title {
    margin: 0;
    font-size: 15px;
    font-weight: 600;
    line-height: 1.4;
    letter-spacing: -0.01em;
    color: var(--text-primary);
  }

  .q-sub {
    margin: 0;
    font-size: 12.5px;
    font-weight: 400;
    color: var(--text-muted);
  }

  .q-list {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .q-card.answered :global(.q-opt) {
    cursor: default;
  }

  .q-card.answered :global(.q-opt:hover) {
    background: transparent;
  }

  .q-card.answered :global(.q-opt[data-selected="false"]) {
    opacity: 0.52;
  }

  .q-card.answered :global(.q-opt[data-selected="false"]:hover .q-key) {
    background: var(--bg-surface-muted);
    color: var(--text-secondary);
  }

  .q-opt-label {
    flex: 1;
    min-width: 0;
    font-weight: 400;
    line-height: 1.4;
    color: var(--text-primary);
  }

  .q-other-row {
    cursor: text;
  }

  .q-other-input {
    flex: 1;
    min-width: 0;
    border: none;
    background: transparent;
    color: var(--text-primary);
    font-size: 14px;
    font-weight: 400;
    line-height: 1.4;
    padding: 0;
    outline: none;
  }

  .q-other-input::placeholder {
    color: var(--text-muted);
  }

  .q-footer {
    display: flex;
    justify-content: flex-end;
    padding: 4px 8px 0;
  }

  .q-done-btn {
    height: 34px;
    padding: 0 18px;
  }
</style>
