#!/usr/bin/env python3
"""Row 1 — agents are the navigation: threads, empty, create, thread sheet,
and the desktop pool as a resource readout (not a place you start from).
"""

from parts import (head, script, phone, svg, dots, dot, ring_dot, monogram,
                   top_bar, status_line, status_dyn, composer, bottom_fade, desk_chip,
                   BLACK, RAISED, CARD, CONTROL, HAIR, EDGE, GLASS, GLASS_EDGE,
                   INK, SOFT, SECOND, GREY, META, DIM, ACCENT, ACCENT_INK,
                   LIVE, AMBER, AMBER_INK, RED, IDLE, STOPPED, CONTROL_RING, I)

PV = {"$preview": {"width": 390, "height": 844}}


# ------------------------------------------------------------- list chrome --

def list_top():
    """S2 list header. Host dots stay; the pool is a readout beside them,
    never a tab — you never pick a desktop before messaging an agent."""
    return f"""
  <div style="position: absolute; top: 50px; left: 16px; right: 16px; height: 56px; display: flex; align-items: center; gap: 10px;">
    <div style="flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 2px;">
      <span style="display: flex; align-items: center; gap: 12px; font-size: 16px; font-weight: 600;">
        <span style="display: flex; align-items: center; gap: 6px;">{dot(LIVE)}Pro</span>
        <span style="display: flex; align-items: center; gap: 6px;">{dot(LIVE)}Air</span>
      </span>
      <a href="cua-pool.dc.html" style="display: flex; align-items: center; gap: 5px; font-size: 12px; color: {META};">
        {svg('desktop', 12, 'currentColor', 1.8)}<span>3 desktops · 1 free</span>
      </a>
    </div>
    <div style="height: 48px; border-radius: 24px; background: {GLASS}; box-shadow: 0 2px 12px rgba(0,0,0,0.5); border: 0.5px solid {GLASS_EDGE}; display: flex; align-items: center; padding: 0 4px;">
      <button type="button" aria-label="Search agents" style="width: 44px; height: 44px; display: flex; align-items: center; justify-content: center; padding: 0; cursor: pointer;">{svg('search', 21, INK, 2)}</button>
      <button type="button" aria-label="More options" style="width: 44px; height: 44px; display: flex; align-items: center; justify-content: center; padding: 0; cursor: pointer;">{dots(20)}</button>
    </div>
  </div>"""


def tab_bar(current="message", plus_href="cua-new.dc.html"):
    tabs = [("sessions", "Sessions", "s2-list.dc.html", None),
            ("tasks", "Tasks", "tA2d-list.dc.html", "2"),
            ("message", "Message", "cua-list.dc.html", "1")]
    out = []
    for tid, label, href, badge in tabs:
        on = tid == current
        fill = f'background: {CONTROL}; ' if on else ''
        col = ACCENT_INK if on else INK
        cur = ' aria-current="page"' if on else ''
        if tid == "sessions":
            ic = ('<svg width="22" height="18" viewBox="0 0 26 22" fill="currentColor" aria-hidden="true">'
                  '<path d="M3 1h12a2.5 2.5 0 0 1 2.5 2.5v7A2.5 2.5 0 0 1 15 13H8.5L4 16.5V13H3A2.5 2.5 0 0 1 .5 10.5v-7A2.5 2.5 0 0 1 3 1z"></path></svg>')
        elif tid == "tasks":
            ic = ('<svg width="20" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" '
                  'stroke-linecap="round" aria-hidden="true"><rect x="2.5" y="4.5" width="15" height="14" rx="2"></rect>'
                  '<path d="M2.5 9h15M6.5 2.5v4M13.5 2.5v4"></path><circle cx="18" cy="17" r="4.2" fill="#242426"></circle>'
                  '<path d="M18 15.3V17l1.2 1"></path></svg>')
        else:
            ic = ('<svg width="21" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" '
                  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
                  '<path d="M4 4.5h16a1.5 1.5 0 0 1 1.5 1.5v9a1.5 1.5 0 0 1-1.5 1.5H9l-5 3.5V17a1.5 1.5 0 0 1-1.5-1.5V6A1.5 1.5 0 0 1 4 4.5z"></path>'
                  '<path d="M7.5 9h9M7.5 12.5h5"></path></svg>')
        bd = ('' if not badge else
              f'<span style="position: absolute; top: 4px; right: 16px; min-width: 18px; height: 18px; border-radius: 9px; '
              f'background: {AMBER}; color: {RAISED}; font-size: 11px; font-weight: 700; display: flex; align-items: center; '
              f'justify-content: center; padding: 0 4px; box-sizing: border-box;">{badge}</span>')
        out.append(f'<a href="{href}"{cur} style="width: 84px; height: 48px; border-radius: 24px; {fill}'
                   f'display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 2px; '
                   f'color: {col}; position: relative;">{ic}'
                   f'<span style="font-size: 10px; font-weight: 600;">{label}</span>{bd}</a>')
    return f"""
  <div style="position: absolute; left: 0; right: 0; bottom: 0; height: 150px; background: linear-gradient(rgba(0,0,0,0), rgba(0,0,0,0.96) 55%); pointer-events: none;"></div>
  <nav aria-label="Tabs" style="position: absolute; left: 16px; bottom: 28px; height: 56px; border-radius: 28px; background: rgba(36,36,38,0.94); box-shadow: 0 4px 24px rgba(0,0,0,0.5); border: 0.5px solid {GLASS_EDGE}; display: flex; align-items: center; padding: 4px; box-sizing: border-box;">
    {''.join(out)}
  </nav>
  <a href="{plus_href}" aria-label="New agent" style="position: absolute; right: 16px; bottom: 28px; width: 56px; height: 56px; border-radius: 28px; background: rgba(36,36,38,0.94); box-shadow: 0 4px 24px rgba(0,0,0,0.5); border: 0.5px solid {GLASS_EDGE}; display: flex; align-items: center; justify-content: center; color: {INK};">
    {svg('plus', 22, 'currentColor', 2.2)}
  </a>"""


# ------------------------------------------------------------ 1. threads --

def board_list():
    """Agent threads: ONE continuous list, newest activity first.

    No status sections. The dot on each monogram already carries the state,
    and grouping by state made the list reorder itself under you whenever an
    agent started or finished. Unread keeps its marker (bold name, its own dot
    colour) without a section; Mark all read moves to the list's ••• menu.
    """
    body = f"""
  <div style="position: absolute; top: 124px; left: 0; right: 0; bottom: 0; overflow: hidden; padding-top: 4px;">
    <sc-for list="{{{{rows}}}}" as="r" hint-placeholder-count="6">
      <a href="{{{{r.href}}}}" style="display: flex; align-items: flex-start; gap: 12px; padding: 0 16px 0 20px; opacity: {{{{r.opacity}}}};">
        <span style="position: relative; width: 38px; height: 38px; flex: 0 0 38px; margin-top: 13px; border-radius: 11px; background: {{{{r.tint}}}}; display: flex; align-items: center; justify-content: center; font-size: 16px; font-weight: 600; color: {SOFT};">
          {{{{r.initial}}}}
          <span style="position: absolute; right: -1px; bottom: -1px; width: 11px; height: 11px; border-radius: 50%; background: {{{{r.dotColor}}}}; border: 2.5px solid {BLACK}; box-sizing: content-box; box-shadow: {{{{r.dotHalo}}}};"></span>
        </span>
        <span style="flex: 1 1 auto; min-width: 0; padding: 11px 0 12px; border-bottom: 0.5px solid {HAIR}; display: flex; flex-direction: column; gap: 2px;">
          <span style="display: flex; align-items: baseline; gap: 8px;">
            <span style="flex: 1 1 auto; min-width: 0; font-size: 17px; line-height: 22px; font-weight: {{{{r.weight}}}}; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{{{{r.name}}}}</span>
            <span style="flex: 0 0 auto; font-size: 13px; color: {META};">{{{{r.when}}}}</span>
          </span>
          <span style="display: flex; align-items: center; gap: 5px; font-size: 15px; line-height: 20px; color: {{{{r.lineColor}}}}; min-width: 0;">
            <sc-if value="{{{{r.ask}}}}" hint-placeholder-val="{{{{false}}}}">
              <svg style="flex: 0 0 14px;" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="{AMBER}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['ask']}<circle cx="12" cy="14.2" r="0.5" fill="{AMBER}"></circle></svg>
            </sc-if>
            <sc-if value="{{{{r.live}}}}" hint-placeholder-val="{{{{false}}}}">
              <span style="width: 7px; height: 7px; flex: 0 0 7px; border-radius: 50%; background: {LIVE}; box-shadow: 0 0 0 3px rgba(48,209,88,0.25);"></span>
            </sc-if>
            <span style="white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{{{{r.line}}}}</span>
          </span>
          <span style="display: flex; align-items: center; gap: 6px; font-size: 13px; line-height: 18px; color: {META}; white-space: nowrap; overflow: hidden;">
            <span style="min-width: 0; overflow: hidden; text-overflow: ellipsis;">{{{{r.about}}}}</span>
            <sc-if value="{{{{r.hasDesk}}}}" hint-placeholder-val="{{{{false}}}}">
              <span style="flex: 0 0 auto; display: inline-flex; align-items: center; gap: 4px; color: {{{{r.deskColor}}}};">
                <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['desktop']}</svg>{{{{r.desk}}}}
              </span>
            </sc-if>
          </span>
        </span>
      </a>
    </sc-for>
  </div>
  <div style="position: absolute; top: 0; left: 0; right: 0; height: 124px; background: {BLACK};"></div>
{list_top()}
{tab_bar()}"""
    logic = f"""
  renderVals() {{
    const tint = {{ Mail: '#3A5A8C', Scout: '#3F6B52', Patch: '#5E4A7D', Ledger: '#7A5A38',
                   Archivist: '#3F5F6B', Booker: '#6B4448' }};
    const who = (name, color, halo) => ({{
      name, initial: name[0], tint: tint[name] || '#4A4A52', dotColor: color,
      dotHalo: halo ? '0 0 0 2px ' + color + '44' : 'none'
    }});
    const row = (o) => Object.assign({{ href: 'cua-chat.dc.html', weight: '400', lineColor: '{GREY}',
      ask: false, live: false, opacity: '1', hasDesk: false, desk: '', deskColor: '{META}' }}, o);
    // Newest activity first. Status never reorders this list.
    const rows = [
      row(Object.assign(who('Mail', '{AMBER}', true), {{
        href: 'cua-signin.dc.html', when: '1m', weight: '600', ask: true,
        line: 'Waiting for you to sign in to Google', lineColor: '{AMBER}',
        about: 'Inbox triage and replies', hasDesk: true, desk: 'Desktop 2' }})),
      row(Object.assign(who('Patch', '{LIVE}', true), {{
        when: '4m', live: true, line: 'Working \u00b7 running the test suite', lineColor: '{LIVE}',
        about: 'Code fixes in lfg \u00b7 never needs a desktop' }})),
      row(Object.assign(who('Scout', '{LIVE}', true), {{
        when: '12m', live: true, line: 'Working \u00b7 comparing six supplier sites', lineColor: '{LIVE}',
        about: 'Market research', hasDesk: true, desk: 'Desktop 1' }})),
      row(Object.assign(who('Ledger', '#BF5AF0', false), {{
        when: '1h', weight: '600', line: 'New reply \u00b7 7 receipts filed', lineColor: '#D1D1D6',
        about: 'Expenses and receipts' }})),
      row(Object.assign(who('Booker', '{AMBER}', false), {{
        when: '4h', opacity: '0.5', line: 'Air is offline \u00b7 it will use a desktop on Pro',
        lineColor: '{AMBER_INK}', about: 'Travel and bookings' }})),
      row(Object.assign(who('Archivist', '{IDLE}', false), {{
        when: '2d', line: 'Ready for your next message', about: 'Reading queue and notes' }}))
    ];
    return {{ rows }};
  }}"""
    return head("Cua \u00b7 Agent threads") + phone(body) + script(PV, logic)


# -------------------------------------------------------------- 2. empty --

def board_empty():
    body = f"""
  <div style="position: absolute; top: 124px; left: 32px; right: 32px; bottom: 190px; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 13px; text-align: center;">
    <span style="display: flex; align-items: center;">
      <span style="width: 54px; height: 54px; border-radius: 16px; background: #3A5A8C; display: flex; align-items: center; justify-content: center; font-size: 22px; font-weight: 600; color: {SOFT}; transform: rotate(-8deg);">M</span>
      <span style="width: 56px; height: 56px; border-radius: 17px; background: #3F6B52; display: flex; align-items: center; justify-content: center; font-size: 23px; font-weight: 600; color: {SOFT}; margin: 0 -8px; z-index: 2;">S</span>
      <span style="width: 54px; height: 54px; border-radius: 16px; background: #5E4A7D; display: flex; align-items: center; justify-content: center; font-size: 22px; font-weight: 600; color: {SOFT}; transform: rotate(8deg);">P</span>
    </span>
    <span style="font-size: 22px; line-height: 28px; font-weight: 600; margin-top: 8px;">No agents yet</span>
    <span style="font-size: 16px; line-height: 22px; color: {SECOND};">An agent is someone you message. Give it a name and standing instructions, and it keeps that conversation and what it has learned from then on.</span>
    <a href="cua-new.dc.html" style="margin-top: 6px; height: 50px; padding: 0 22px; border-radius: 25px; background: {ACCENT}; color: {INK}; font-size: 17px; font-weight: 600; display: flex; align-items: center; gap: 8px;">
      {svg('plus', 17, 'currentColor', 2.4)}New agent</a>
    <span style="font-size: 13px; line-height: 18px; color: {META};">Your agents share your project files and a pool of desktops. You never have to pick one.</span>
  </div>
{list_top()}
{tab_bar()}"""
    return head("Cua · No agents yet") + phone(body) + script(PV, "  renderVals() { return {}; }")


# ------------------------------------------------------------- 3. create --

def sheet_shell(title, inner, lead="Close", lead_href="cua-list.dc.html", top=96):
    return f"""
  <div aria-hidden="true" style="position: absolute; inset: 0; background: rgba(0,0,0,0.5);"></div>
  <section role="dialog" aria-label="{title}" style="position: absolute; left: 0; right: 0; top: {top}px; bottom: 0; border-radius: 34px 34px 0 0; background: {RAISED}; border-top: 0.5px solid {GLASS_EDGE}; display: flex; flex-direction: column;">
    <div aria-hidden="true" style="height: 20px; display: flex; align-items: center; justify-content: center; flex: none;"><span style="width: 36px; height: 5px; border-radius: 3px; background: {CONTROL};"></span></div>
    <div style="height: 44px; padding: 0 16px; display: flex; align-items: center; gap: 8px; flex: none;">
      <a href="{lead_href}" style="min-width: 60px; min-height: 44px; display: flex; align-items: center; font-size: 17px; color: {ACCENT_INK};">{lead}</a>
      <h1 style="flex: 1 1 auto; margin: 0; text-align: center; font-size: 17px; font-weight: 600;">{title}</h1>
      <span style="min-width: 60px;"></span>
    </div>
    <div style="flex: 1 1 auto; overflow-y: auto; padding: 6px 16px 0;">{inner}</div>
  </section>"""


def row_item(label, value="", sub=None, chevron=True, icon=None, value_color=None, last=False):
    ch = (f'<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="{DIM}" stroke-width="2.6" '
          f'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I["chev_r"]}</svg>') if chevron else ''
    ic = f'{svg(icon, 17, GREY)}' if icon else ''
    s = (f'<span style="font-size: 13px; line-height: 17px; color: {META};">{sub}</span>') if sub else ''
    bb = '' if last else f'border-bottom: 0.5px solid {HAIR};'
    v = (f'<span style="font-size: 16px; color: {value_color or SECOND}; white-space: nowrap;">{value}</span>'
         if value else '')
    return (f'<div style="min-height: 52px; padding: 10px 14px; {bb} display: flex; align-items: center; gap: 10px;">{ic}'
            f'<span style="flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 1px;">'
            f'<span style="font-size: 16px;">{label}</span>{s}</span>{v}{ch}</div>')


def board_new():
    seg = f"""
      <div role="tablist" aria-label="Model" style="height: 34px; border-radius: 9px; background: rgba(118,118,128,0.24); padding: 2px; box-sizing: border-box; display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); margin: 8px 0 6px;">
        <button role="tab" aria-selected="{{{{codexOn}}}}" onClick="{{{{pickCodex}}}}" type="button" style="border-radius: 7px; background: {{{{codexBg}}}}; color: {{{{codexFg}}}}; font-size: 14px; font-weight: {{{{codexW}}}}; cursor: pointer;">Codex</button>
        <button role="tab" aria-selected="{{{{claudeOn}}}}" onClick="{{{{pickClaude}}}}" type="button" style="border-radius: 7px; background: {{{{claudeBg}}}}; color: {{{{claudeFg}}}}; font-size: 14px; font-weight: {{{{claudeW}}}}; cursor: pointer;">Claude Code</button>
      </div>"""
    inner = f"""
    <div style="display: flex; align-items: center; gap: 12px; padding: 2px 2px 14px;">
      <span style="width: 52px; height: 52px; flex: 0 0 52px; border-radius: 15px; background: #3A5A8C; display: flex; align-items: center; justify-content: center; font-size: 22px; font-weight: 600; color: {SOFT};">M</span>
      <input aria-label="Agent name" value="Mail" style="flex: 1 1 auto; min-width: 0; height: 48px; border: 0; border-radius: 14px; background: {CARD}; padding: 0 14px; font-size: 20px; font-weight: 600; color: {INK}; outline: none;">
    </div>

    <div style="font-size: 12px; font-weight: 600; letter-spacing: 0.04em; text-transform: uppercase; color: {META}; margin: 2px 0 7px 2px;">Instructions</div>
    <div style="border-radius: 14px; background: {CARD}; padding: 12px 14px; font-size: 15px; line-height: 21px; color: {SOFT};">Read my inbox each morning. Draft replies to anything on the design review thread, in my voice, short. Never send without asking me first.</div>
    <div style="font-size: 13px; line-height: 18px; color: {META}; margin: 8px 2px 0;">This is the agent’s personality. It stays with this thread and is not shared with your other agents.</div>

    <div style="font-size: 12px; font-weight: 600; letter-spacing: 0.04em; text-transform: uppercase; color: {META}; margin: 16px 0 0 2px;">Model</div>
    {seg}
    <div style="font-size: 13px; line-height: 18px; color: {META}; margin: 0 2px;">{{{{modelNote}}}}</div>

    <div style="font-size: 12px; font-weight: 600; letter-spacing: 0.04em; text-transform: uppercase; color: {META}; margin: 16px 0 7px 2px;">Access</div>
    <div style="border-radius: 14px; background: {CARD}; overflow: hidden;">
      {row_item('Project files', 'lfg', sub='Shared with your other agents', icon='folder')}
      {row_item('Accounts', 'None yet', sub='It asks in the chat when it needs one', icon='key', last=True)}
    </div>
    <div style="font-size: 13px; line-height: 18px; color: {META}; margin: 10px 2px 0;">Desktops are shared. This agent borrows one when it needs a screen and gives it back when it’s done — you never pick one.</div>
    <button type="button" style="position: absolute; left: 16px; right: 16px; bottom: 34px; height: 50px; border-radius: 25px; background: {ACCENT}; color: {INK}; font-size: 17px; font-weight: 600; cursor: pointer;">Create agent</button>"""
    body = f"""
{list_top()}
  <div style="position: absolute; top: 130px; left: 20px; right: 20px; display: flex; flex-direction: column; gap: 18px; opacity: 0.4;">
    <span style="width: 62%; height: 13px; border-radius: 6px; background: rgba(255,255,255,0.08);"></span>
  </div>
{sheet_shell('New agent', inner, top=76)}"""
    logic = f"""
  renderVals() {{
    const a = (this.state && this.state.model) || 'codex';
    const on = {{ bg: 'rgba(255,255,255,0.18)', fg: '{INK}', w: '600' }};
    const off = {{ bg: 'transparent', fg: '{SECOND}', w: '500' }};
    const c = a === 'codex' ? on : off, l = a === 'claude' ? on : off;
    return {{
      codexOn: a === 'codex' ? 'true' : 'false', claudeOn: a === 'claude' ? 'true' : 'false',
      codexBg: c.bg, codexFg: c.fg, codexW: c.w, claudeBg: l.bg, claudeFg: l.fg, claudeW: l.w,
      modelNote: a === 'codex'
        ? 'Can borrow a desktop \\u2014 opens apps, clicks and types on a screen.'
        : 'Works in files and the terminal. It never needs a desktop, so it never waits for one.',
      pickCodex: () => this.setState({{ model: 'codex' }}),
      pickClaude: () => this.setState({{ model: 'claude' }})
    }};
  }}"""
    return head("Cua · New agent") + phone(body) + script(PV, logic)


# -------------------------------------------------------- 4. thread sheet --

def board_sheet():
    """Everything that belongs to the THREAD, plus the desktop it happens to
    hold. Releasing a desktop is a resource action, worded as one."""
    # With no desktop the first desktop tile OPENS one, and Take control dims
    # because there is nothing to take.
    tiles = [("edit", "Instructions", None, None), ("file", "Memory", None, None),
             ("key", "Accounts", None, None), ("folder", "Project files", None, None),
             ("desktop", "{{deskTile}}", "{{deskTileHref}}", "{{deskTileInk}}"),
             ("hand", "Take control", "cua-handoff.dc.html", "{{takeInk}}")]
    tg = []
    for icon, label, href, ink in tiles:
        tag, extra = ("a", f' href="{href}"') if href else ("div", "")
        col = ink or SOFT
        tg.append(f'<{tag}{extra} style="height: 64px; border-radius: 16px; background: {CARD}; display: flex; '
                  f'flex-direction: column; align-items: center; justify-content: center; gap: 5px; '
                  f'font-size: 12px; color: {col};">'
                  f'<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="{ink or SECOND}" '
                  f'stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
                  f'{I[icon]}</svg>{label}</{tag}>')
    inner = f"""
    <div style="display: flex; align-items: center; gap: 12px; padding: 0 2px 12px;">
      {monogram('Mail', size=42, status=LIVE, halo=True)}
      <span style="flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 2px;">
        <span style="font-size: 20px; font-weight: 600;">Mail</span>
        <span style="font-size: 13px; color: {META};">Codex gpt-6.1 · 3 weeks old · 412 messages</span>
      </span>
    </div>
    <div style="display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 8px;">{''.join(tg)}</div>

    <div style="font-size: 12px; font-weight: 600; letter-spacing: 0.04em; text-transform: uppercase; color: {META}; margin: 14px 0 6px 2px;">Only this agent</div>
    <div style="border-radius: 14px; background: {CARD}; overflow: hidden;">
      {row_item('Instructions', '', sub='“Never send without asking me first…”', icon='edit')}
      {row_item('What it remembers', '34 notes', sub='People, threads and your tone', icon='file')}
      {row_item('Google', 'connected', sub='Mail only · your other agents can’t use it', icon='key', value_color=LIVE, last=True)}
    </div>

    <div style="font-size: 12px; font-weight: 600; letter-spacing: 0.04em; text-transform: uppercase; color: {META}; margin: 13px 0 6px 2px;">Shared with your agents</div>
    <div style="border-radius: 14px; background: {CARD}; overflow: hidden;">
      {row_item('Project files', 'lfg', sub='Read and write · 4 agents use these', icon='folder', last=True)}
    </div>

    <div style="font-size: 12px; font-weight: 600; letter-spacing: 0.04em; text-transform: uppercase; color: {META}; margin: 13px 0 6px 2px;">Desktop right now</div>
    <sc-if value="{{{{held}}}}" hint-placeholder-val="{{{{false}}}}">
      <div style="border-radius: 14px; background: {CARD}; overflow: hidden;">
        <div style="min-height: 50px; padding: 9px 14px; border-bottom: 0.5px solid {HAIR}; display: flex; align-items: center; gap: 10px;">
          {dot(LIVE, halo=True)}<span style="flex: 1 1 auto; font-size: 16px;">Desktop 2 on Pro</span>
          <span style="font-size: 13px; color: {META};">held 4m</span>
        </div>
        <button type="button" style="width: 100%; min-height: 50px; padding: 9px 14px; display: flex; align-items: center; gap: 10px; text-align: left; cursor: pointer;">
          {svg('refresh', 17, ACCENT_INK)}<span style="flex: 1 1 auto; font-size: 16px; color: {ACCENT_INK};">Give the desktop back</span>
        </button>
      </div>
    </sc-if>
    <sc-if value="{{{{free}}}}" hint-placeholder-val="{{{{true}}}}">
      <div style="border-radius: 14px; background: {CARD}; overflow: hidden;">
        <div style="min-height: 50px; padding: 9px 14px; border-bottom: 0.5px solid {HAIR}; display: flex; align-items: center; gap: 10px;">
          {dot(STOPPED)}<span style="flex: 1 1 auto; font-size: 16px; color: {SECOND};">None \u2014 Mail doesn\u2019t need one</span>
        </div>
        <a href="cua-alloc.dc.html" style="min-height: 50px; padding: 9px 14px; display: flex; align-items: center; gap: 10px;">
          {svg('desktop', 17, ACCENT_INK)}<span style="flex: 1 1 auto; font-size: 16px; color: {ACCENT_INK};">Open a desktop</span>
        </a>
      </div>
    </sc-if>
    <div style="font-size: 13px; line-height: 18px; color: {META}; margin: 9px 2px 0;">{{{{deskFoot}}}}</div>"""
    body = f"""
{top_bar('Mail', status_dyn())}
{sheet_shell('Agent', inner, top=44)}"""
    logic = f"""
  renderVals() {{
    const v = this.props.desktop || 'none';
    const held = v === 'held';
    const line = (c, label, tail) => ({{ dotColor: c, dotHalo: 'none', statusColor: c, statusLabel: label, statusTail: tail }});
    return Object.assign({{}}, held
      ? line('{LIVE}', 'Working \u00b7 2m', ' \u00b7 Desktop 2')
      : line('{LIVE}', 'Working \u00b7 18s', ' \u00b7 no desktop needed'), {{
      held, free: !held,
      deskTile: held ? 'Watch desktop' : 'Open desktop',
      deskTileHref: held ? 'cua-watch.dc.html' : 'cua-alloc.dc.html',
      deskTileInk: held ? '{SOFT}' : '{ACCENT_INK}',
      takeInk: held ? '{SOFT}' : '{DIM}',
      deskFoot: held
        ? 'Mail keeps this conversation either way, and takes another desktop next time it needs a screen.'
        : 'Chat, files and API work don\u2019t need one. Mail asks for a desktop when its next step does \u2014 or you can open one here.'
    }});
  }}"""
    props = dict(PV, desktop={"editor": "enum", "options": ["none", "held"], "default": "none"})
    return head("Cua · Thread sheet") + phone(body) + script(props, logic)


# ----------------------------------------------------------- 5. pool view --

def board_pool():
    """Desktops as a resource readout, reached from the header line. It shows
    who holds what, including when that is you."""
    rows = [
        (LIVE, "Desktop 1", "Pro", "Scout", "Comparing six supplier sites", "12m", LIVE, False, 1),
        (CONTROL_RING, "Desktop 2", "Pro", "Mail", "You have control · Mail is paused", "1m", CONTROL_RING, True, 1),
        (IDLE, "Desktop 3", "Pro", None, "Free · stops itself in 11m", "idle 4m", META, False, 1),
        (AMBER, "Desktop 4", "Air", None, "Unreachable — Air is offline", "14m", AMBER_INK, False, 0.5),
    ]
    rh = ""
    for dotc, name, host, who, line, when, lc, locked, op in rows:
        mark = ring_dot(AMBER) if dotc == AMBER else dot(dotc, halo=(dotc == LIVE))
        if who:
            owner = (f'<span style="display: inline-flex; align-items: center; gap: 6px;">'
                     f'{monogram(who, size=20, radius=6)}'
                     f'<span style="font-size: 13px; color: {SECOND};">{who}</span></span>')
        else:
            owner = f'<span style="font-size: 13px; color: {META};">No agent</span>'
        lock = f'{svg("hand", 13, CONTROL_RING, 2)}' if locked else ''
        rh += (f'<div style="display: flex; align-items: flex-start; gap: 12px; padding: 0 16px 0 20px; opacity: {op};">'
               f'<span style="padding-top: 18px;">{mark}</span>'
               f'<span style="flex: 1 1 auto; min-width: 0; padding: 12px 0 13px; border-bottom: 0.5px solid {HAIR}; '
               f'display: flex; flex-direction: column; gap: 3px;">'
               f'<span style="display: flex; align-items: baseline; gap: 8px;">'
               f'<span style="flex: 1 1 auto; font-size: 17px; line-height: 22px; font-weight: 500;">{name}</span>'
               f'<span style="font-size: 13px; color: {META};">{host} · {when}</span></span>'
               f'<span style="display: flex; align-items: center; gap: 6px; font-size: 14px; color: {lc};">'
               f'{lock}<span style="min-width: 0; overflow: hidden; text-overflow: ellipsis;">{line}</span></span>'
               f'<span>{owner}</span></span></div>')
    body = f"""
  <div style="position: absolute; top: 112px; left: 0; right: 0; bottom: 0; overflow: hidden;">
    <div style="padding: 8px 20px 4px; font-size: 13px; line-height: 18px; color: {META};">Agents borrow a desktop when they need a screen and give it back when they’re done. One agent at a time on each desktop.</div>
    <div style="display: flex; align-items: center; gap: 8px; padding: 12px 20px 2px; font-size: 15px;">
      <span style="font-weight: 600; color: {GREY};">On Pro</span><span style="color: {META};">3 of 3 in use</span>
      <span style="flex: 1 1 auto;"></span>
      <span style="font-size: 13px; color: {META};">limit 3</span>
    </div>
    <div style="display: flex; align-items: center; gap: 7px; padding: 0 20px 8px; font-size: 13px; color: {META};">
      <span style="width: 54px; height: 6px; border-radius: 3px; background: {CARD}; overflow: hidden; flex: 0 0 54px;">
        <span style="display: block; width: 62%; height: 6px; border-radius: 3px; background: {AMBER};"></span>
      </span>
      <span>6.1 GB free · 4 GB kept for the host</span>
    </div>
    {rh}
    <div style="margin: 14px 16px 0; border-radius: 14px; background: {CARD}; padding: 11px 13px; display: flex; align-items: center; gap: 10px;">
      <span style="position: relative; width: 26px; height: 26px; flex: 0 0 26px; border-radius: 8px; background: #3F6B52; display: flex; align-items: center; justify-content: center; font-size: 12px; font-weight: 600; color: {SOFT};">S</span>
      <span style="flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 1px;">
        <span style="font-size: 14px; font-weight: 500;">Scout is waiting for one</span>
        <span style="font-size: 12px; color: {AMBER_INK};">Starting another would leave 3.0 GB · 40s</span>
      </span>
    </div>
    <div style="padding: 14px 20px 0; font-size: 13px; line-height: 18px; color: {META};">A desktop waiting on a sign-in, or with a human in control, is never handed to another agent. LFG starts one more only while Pro keeps 4 GB free.</div>
  </div>
{top_bar('Desktops', status_line(LIVE, '3 in use', ' · 1 free'), back='cua-list.dc.html', menu='cua-list.dc.html')}"""
    return head("Cua · Desktop pool") + phone(body) + script(PV, "  renderVals() { return {}; }")


BOARDS = {
    "cua-list.dc.html": (board_list, 0, 0, 390, 844, "Phone · agent threads, every state"),
    "cua-empty.dc.html": (board_empty, 470, 0, 390, 844, "Phone · no agents yet"),
    "cua-new.dc.html": (board_new, 940, 0, 390, 844, "Phone · create an agent — name, instructions, access"),
    "cua-sheet.dc.html": (board_sheet, 1410, 0, 390, 844, "Phone · thread sheet — private vs shared, and Open desktop when it holds none"),
    "cua-pool.dc.html": (board_pool, 1880, 0, 390, 844, "Phone · the desktop pool — a readout, not a destination"),
}
