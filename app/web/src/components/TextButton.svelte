<script>
  let { onclick, children } = $props();
</script>

<button type="button" {onclick}>{@render children()}</button>

<style>
  button { justify-self: start; height: 26px; padding: 0 12px; border: 0; border-radius: 100px; background: var(--pressed); color: inherit; font-size: 12px; line-height: 16px; font-weight: 500; }
  button:hover { background: color-mix(in srgb, var(--pressed), currentColor 6%); }
  button:focus-visible { outline: none; box-shadow: 0 0 0 3.5px var(--sheet-focus); }
</style>
