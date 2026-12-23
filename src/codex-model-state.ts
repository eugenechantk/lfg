/** Only the current status footer is authoritative; historical headers/turns
 * may name older models. The rollout catches up on the next submitted turn. */
export function codexStatusFooter(pane: string | null): string {
  const lines = pane?.split("\n").map(line => line.trim()).filter(Boolean) ?? [];
  const last = lines.at(-1) ?? "";
  // 0.177 places shortcut hints below the model/cwd status. Only skip this
  // specific chrome, never scan historical transcript or open-picker rows.
  return /^(?:← for agents\s*·\s*)?\? for shortcuts\b/.test(last) ? lines.at(-2) ?? "" : last;
}

export function codexModelFromPane(pane: string | null): string | null {
  const footer = codexStatusFooter(pane);
  return footer.match(/^(gpt-[\w.-]+)(?:\s+[^·]*)?\s+·\s/i)?.[1]?.toLowerCase() ?? null;
}
