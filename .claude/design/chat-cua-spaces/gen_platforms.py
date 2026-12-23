#!/usr/bin/env python3
"""Row 4 — Mac (narrow first, then wide) and iPad, all thread-first."""

from parts import (head, script, svg, dot, ring_dot, monogram, desk, AGENT_TINT, I,
                   BLACK, RAISED, CARD, CONTROL, HAIR, EDGE, GLASS, GLASS_EDGE,
                   INK, SOFT, SECOND, GREY, META, DIM, ACCENT, ACCENT_INK,
                   LIVE, AMBER, AMBER_INK, RED, IDLE, STOPPED, BUBBLE, BUBBLE_INK,
                   CONTROL_RING, IPAD_SEL, FONT, MAC_FONT)

# S2Desk tokens, from desktop/SessionsListS2.swift and dA2-sessions.
D_BG = "#1B1B1E"
D_TITLE = "#F4F4F6"
D_META = "#A8A8B0"
D_SECOND = "#8A8A93"
D_SEP = "rgba(255,255,255,0.06)"
D_CTRL = "rgba(255,255,255,0.07)"
D_SEL = "rgba(255,255,255,0.16)"
D_GREEN = "#32D74B"
D_GREENT = "#5BE37A"
D_AMBER = "#FFB340"
D_ACCENT = "#8FB8FF"
D_FILL = "#3B8EFF"


def traffic():
    return ('<div style="display: flex; gap: 8px; flex: none" aria-hidden="true">'
            '<span style="width: 12px; height: 12px; border-radius: 6px; background: #FF5F57"></span>'
            '<span style="width: 12px; height: 12px; border-radius: 6px; background: #FEBC2E"></span>'
            '<span style="width: 12px; height: 12px; border-radius: 6px; background: #28C840"></span></div>')


def mac_tabs(current="Message"):
    out = []
    for label, badge in [("Sessions", "2"), ("Tasks", "2"), ("Message", "1")]:
        on = label == current
        bg = f'background: {D_SEL}; ' if on else ''
        col = D_TITLE if on else "#C9CBD3"
        b = ('' if not badge else
             f'<span style="min-width: 16px; height: 16px; padding: 0 4px; box-sizing: border-box; border-radius: 8px; '
             f'background: {AMBER}; color: #1A1206; font-size: 10px; font-weight: 800; display: flex; '
             f'align-items: center; justify-content: center">{badge}</span>')
        out.append(f'<span role="tab" aria-selected="{str(on).lower()}" style="height: 26px; display: flex; '
                   f'align-items: center; gap: 6px; padding: 0 11px; border-radius: 13px; {bg}color: {col}; '
                   f'font-size: 12px; font-weight: 600">{label}{b}</span>')
    return (f'<div role="tablist" aria-label="View" style="display: flex; padding: 3px; border-radius: 16px; '
            f'background: {D_CTRL}">{"".join(out)}</div>')


def mac_titlebar():
    return f"""
  <div style="display: flex; align-items: center; gap: 8px; height: 52px; padding: 0 12px 0 14px; flex: none">
    {traffic()}
    <div style="flex: 1; display: flex; justify-content: center">{mac_tabs()}</div>
    <button aria-label="Search agents" style="flex: none; width: 30px; height: 30px; display: flex; align-items: center; justify-content: center; border-radius: 15px; background: {D_CTRL}; color: #D6D7DD">
      <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.7" aria-hidden="true"><circle cx="7" cy="7" r="4.5"></circle><path d="M10.5 10.5 14 14"></path></svg>
    </button>
  </div>"""


def mac_hoststrip():
    return f"""
  <div style="display: flex; align-items: center; gap: 8px; padding: 0 16px 8px; font-size: 12px; color: {D_META}; flex: none">
    <span style="width: 7px; height: 7px; border-radius: 4px; background: {D_GREEN}"></span><span>Pro</span>
    <span style="width: 7px; height: 7px; border-radius: 4px; background: {D_GREEN}; margin-left: 4px"></span><span>Air</span>
    <span style="color: {D_SECOND}">· 3 desktops, 1 free</span>
    <span style="flex: 1"></span>
    <button style="height: 22px; display: flex; align-items: center; gap: 4px; padding: 0 8px; border-radius: 11px; background: rgba(255,255,255,0.06); font-size: 11px; color: #C9CBD3">Most recent
      <svg width="9" height="9" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><path d="M4 6l4 4 4-4"></path></svg>
    </button>
  </div>"""


# ONE list, newest activity first — no status groups.
# name, when, state-dot, line, line colour, about, desktop, opacity
MAC_ROWS = [
    ("Mail", "1m", AMBER, "Waiting for you to sign in to Google", D_AMBER,
     "Inbox triage and replies", "Desktop 2", 1),
    ("Patch", "4m", LIVE, "Working \u00b7 running the test suite", D_META,
     "Code fixes in lfg \u00b7 no desktop", None, 1),
    ("Scout", "12m", LIVE, "Working \u00b7 comparing six supplier sites", D_META,
     "Market research", "Desktop 1", 1),
    ("Ledger", "1h", "#BF5AF0", "New reply \u00b7 7 receipts filed", D_META,
     "Expenses and receipts", None, 1),
    ("Booker", "4h", AMBER, "Air is offline", D_AMBER, "Travel and bookings", None, 0.5),
    ("Archivist", "2d", IDLE, "Ready for your next message", D_META,
     "Reading queue and notes", None, 1),
]


def mac_list(selected="Scout"):
    """One continuous list. Bold name plus the dot colour still marks unread;
    it simply has no section of its own."""
    out = []
    for name, when, dc, line, lc, about, deskname, op in MAC_ROWS:
        tint = AGENT_TINT.get(name, "#4A4A52")
        bold = "700" if name in ("Mail", "Ledger") else "600"
        sel = name == selected
        selbg = f'background: {IPAD_SEL}; ' if sel else ''
        deskbit = ('' if not deskname else
                   f'<span style="display: inline-flex; align-items: center; gap: 3px; color: {D_SECOND};">'
                   f'<svg width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" '
                   f'stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
                   f'{I["desktop"]}</svg>{deskname}</span>')
        out.append(
            f'<a href="#" style="display: flex; align-items: stretch; gap: 10px; padding-left: 16px; '
            f'opacity: {op}; {selbg}">'
            f'<span style="flex: 0 0 30px; padding-top: 11px;">'
            f'<span style="position: relative; display: flex; width: 30px; height: 30px; border-radius: 9px; '
            f'background: {tint}; align-items: center; justify-content: center; font-size: 13px; '
            f'font-weight: 600; color: {SOFT};">{name[0]}'
            f'<span style="position: absolute; right: -1px; bottom: -1px; width: 9px; height: 9px; '
            f'border-radius: 50%; background: {dc}; border: 2px solid {D_BG}; box-sizing: content-box;"></span>'
            f'</span></span>'
            f'<span style="flex: 1; min-width: 0; display: flex; align-items: center; gap: 10px; '
            f'padding: 9px 14px 10px 0; border-bottom: 1px solid {D_SEP}">'
            f'<span style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 2px">'
            f'<span style="display: flex; align-items: baseline; gap: 8px;">'
            f'<span style="flex: 1; min-width: 0; font-size: 14px; font-weight: {bold}; white-space: nowrap; '
            f'overflow: hidden; text-overflow: ellipsis">{name}</span>'
            f'<span style="font-size: 11px; color: {D_SECOND}; font-variant-numeric: tabular-nums;">{when}</span></span>'
            f'<span style="font-size: 12px; color: {lc}; white-space: nowrap; overflow: hidden; '
            f'text-overflow: ellipsis">{line}</span>'
            f'<span style="display: flex; align-items: center; gap: 6px; font-size: 11px; color: {D_SECOND}; '
            f'white-space: nowrap; overflow: hidden;">'
            f'<span style="min-width: 0; overflow: hidden; text-overflow: ellipsis;">{about}</span>{deskbit}</span>'
            f'</span></span></a>')
    return "".join(out)


# --------------------------------------------------------- 16. Mac narrow --

def mac_chat_column(w, show_stage=True):
    stage = ""
    if show_stage:
        stage = f"""
    <a href="#" style="margin: 0 12px 8px; height: 38px; border-radius: 19px; background: rgba(255,255,255,0.05); border: 1px solid {D_SEP}; display: flex; align-items: center; gap: 9px; padding: 0 11px 0 4px; flex: none;">
      <span style="display: block; width: 48px; height: 30px; border-radius: 6px; overflow: hidden; position: relative; background: linear-gradient(150deg, #332A4A, #1A172B);">
        <span style="position: absolute; left: 14%; top: 22%; right: 12%; bottom: 14%; border-radius: 2px; background: #202124; border: 0.5px solid rgba(255,255,255,0.12);"></span>
        <span style="position: absolute; left: 18%; top: 44%; width: 24%; height: 3px; border-radius: 2px; background: #8AB4F8;"></span>
      </span>
      <span style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 1px;">
        <span style="font-size: 12px; font-weight: 600; color: {D_TITLE};">Desktop 1</span>
        <span style="display: flex; align-items: center; gap: 5px; font-size: 11px; color: {D_GREENT};">
          <span style="width: 6px; height: 6px; border-radius: 3px; background: {D_GREEN};"></span>Scout is driving</span>
      </span>
      <span style="font-size: 12px; font-weight: 600; color: {D_ACCENT};">Watch</span>
    </a>"""
    return f"""
  <div style="flex: 1; min-height: 0; display: flex; flex-direction: column;">
    <div style="flex: 1; min-height: 0; overflow: hidden; display: flex; flex-direction: column; justify-content: flex-end; gap: 11px; padding: 12px 14px;">
      <div style="align-self: flex-end; max-width: {w - 120}px; background: {BUBBLE}; color: {BUBBLE_INK}; border-radius: 15px; padding: 7px 11px; font-size: 13px; line-height: 18px;">check what the three suppliers changed on their pricing pages</div>
      <div style="display: flex; align-items: center; gap: 7px; color: {D_SECOND};">
        <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['desktop']}</svg>
        <span style="flex: 1; font-size: 12px;">Took Desktop 1 — it was free</span>
      </div>
      <div style="font-size: 13px; line-height: 19px; color: {D_TITLE};">Two of the three have changed since last week. Panels are up 4%, the other two held.</div>
      <div style="border-radius: 12px; background: rgba(255,255,255,0.05); border: 1px solid rgba(255,159,10,0.40); padding: 9px 11px; display: flex; flex-direction: column; gap: 6px;">
        <span style="display: flex; align-items: center; gap: 6px; font-size: 10px; font-weight: 700; letter-spacing: 0.4px; text-transform: uppercase; color: {D_AMBER};">
          <span style="width: 6px; height: 6px; border-radius: 3px; background: {AMBER};"></span>Waiting for you</span>
        <span style="font-size: 13px; font-weight: 600; color: {D_TITLE};">Email the panel supplier for a revised quote?</span>
        <span style="display: flex; gap: 6px; margin-top: 2px;">
          <span style="height: 24px; padding: 0 11px; border-radius: 12px; background: {D_FILL}; color: #FFFFFF; font-size: 12px; font-weight: 600; display: flex; align-items: center;">Send it</span>
          <span style="height: 24px; padding: 0 11px; border-radius: 12px; background: {D_CTRL}; color: {D_TITLE}; font-size: 12px; font-weight: 600; display: flex; align-items: center;">Keep as draft</span>
        </span>
      </div>
    </div>
{stage}
    <div style="margin: 0 12px 12px; min-height: 66px; border-radius: 16px; background: rgba(255,255,255,0.05); border: 1px solid {D_SEP}; padding: 9px 8px 8px 12px; display: flex; flex-direction: column; justify-content: space-between; flex: none;">
      <span style="font-size: 13px; color: {D_SECOND};">Message Scout…</span>
      <span style="display: flex; align-items: center; gap: 7px;">
        <span style="height: 22px; padding: 0 8px; border-radius: 11px; background: {D_CTRL}; display: flex; align-items: center; font-size: 11px; color: #C9CBD3;">Codex gpt-6.1 · High</span>
        <span style="flex: 1;"></span>
        <span style="width: 26px; height: 26px; border-radius: 13px; background: {D_TITLE}; display: flex; align-items: center; justify-content: center;">
          <span style="width: 9px; height: 9px; border-radius: 2px; background: {D_BG};"></span></span>
      </span>
    </div>
  </div>"""


def board_mac():
    list_view = f"""
{mac_titlebar()}
{mac_hoststrip()}
  <div style="flex: 1; min-height: 0; overflow: auto; display: flex; flex-direction: column; padding-bottom: 12px; border-top: 1px solid {D_SEP}">
    {mac_list(selected='')}
  </div>"""
    chat_view = f"""
  <div style="display: flex; align-items: center; gap: 8px; height: 52px; padding: 0 12px 0 14px; flex: none">
    {traffic()}
    <button aria-label="Back to agents" style="flex: none; width: 26px; height: 26px; margin-left: 4px; border-radius: 13px; background: {D_CTRL}; display: flex; align-items: center; justify-content: center; color: {D_TITLE}; cursor: pointer;">
      <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['back']}</svg></button>
    <span style="flex: 1; min-width: 0; display: flex; align-items: center; gap: 8px; justify-content: center;">
      <span style="width: 22px; height: 22px; border-radius: 7px; background: #3F6B52; display: flex; align-items: center; justify-content: center; font-size: 11px; font-weight: 600; color: {SOFT};">S</span>
      <span style="display: flex; flex-direction: column;">
        <span style="font-size: 13px; font-weight: 600;">Scout</span>
        <span style="display: flex; align-items: center; gap: 5px; font-size: 11px; color: {D_META};">
          <span style="width: 6px; height: 6px; border-radius: 3px; background: {D_GREEN};"></span>
          <span style="color: {D_GREENT}; font-weight: 600;">Working · 12m</span><span>· Desktop 1</span></span>
      </span>
    </span>
    <button aria-label="Agent options" style="flex: none; width: 26px; height: 26px; border-radius: 13px; background: {D_CTRL}; display: flex; align-items: center; justify-content: center; color: {D_TITLE}; cursor: pointer;">
      <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" aria-hidden="true">{I['tools']}</svg></button>
  </div>
{mac_chat_column(400)}"""
    body = (f'<sc-if value="{{{{isList}}}}" hint-placeholder-val="{{{{true}}}}">{list_view}</sc-if>'
            f'<sc-if value="{{{{isChat}}}}" hint-placeholder-val="{{{{false}}}}">{chat_view}</sc-if>')
    logic = """
  renderVals() {
    const v = this.props.view || 'list';
    return { isList: v === 'list', isChat: v === 'chat' };
  }"""
    props = {"view": {"editor": "enum", "options": ["list", "chat"], "default": "list"},
             "$preview": {"width": 400, "height": 860}}
    shell = (f'<div style="width: 400px; height: 860px; box-sizing: border-box; display: flex; '
             f'flex-direction: column; background: {D_BG}; color: {D_TITLE}; font-family: {MAC_FONT}; '
             f'font-size: 13px; line-height: 1.35;">{body}</div>')
    return head("Cua · Mac narrow window") + shell + script(props, logic)


# ----------------------------------------------------------- 17. Mac wide --

def desk_pane(x, y, w, h, controlling=False, radius=14, agent="Scout", desktop="Desktop 1"):
    tint = AGENT_TINT.get(agent, "#4A4A52")
    if controlling:
        chip = (f'<span style="height: 26px; padding: 0 10px; border-radius: 13px; background: {CONTROL_RING}; '
                f'display: flex; align-items: center; gap: 5px; font-size: 12px; font-weight: 600; color: #FFFFFF;">'
                f'{svg("hand", 12, "#FFFFFF", 2)}You are driving</span>')
    else:
        chip = (f'<span style="display: flex; align-items: center; gap: 6px; font-size: 12px; color: {D_META};">'
                f'<span style="width: 18px; height: 18px; border-radius: 5px; background: {tint}; display: flex; '
                f'align-items: center; justify-content: center; font-size: 10px; font-weight: 600; color: {SOFT};">'
                f'{agent[0]}</span><span style="color: {D_TITLE}; font-weight: 600;">{agent}</span> is driving</span>')
    action = "Release" if controlling else "Take control"
    ring = (f'<span aria-hidden="true" style="position: absolute; inset: 0; border: 2px solid {CONTROL_RING}; '
            f'border-radius: 8px; pointer-events: none;"></span>' if controlling else '')
    head_h = 38
    dh = h - head_h - 12
    dw = round(dh * 16 / 10)
    if dw > w - 16:
        dw = w - 16
        dh = round(dw * 10 / 16)
    off = (w - dw) // 2
    return f"""
  <div style="position: absolute; left: {x}px; top: {y}px; width: {w}px; height: {h}px; border-radius: {radius}px; background: #121214; border: 1px solid {D_SEP}; overflow: hidden;">
    <div style="height: {head_h}px; display: flex; align-items: center; gap: 8px; padding: 0 8px 0 12px; border-bottom: 1px solid {D_SEP};">
      <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="{D_SECOND}" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['desktop']}</svg>
      <span style="font-size: 12px; font-weight: 600; color: {D_TITLE};">{desktop}</span>
      <span style="width: 1px; height: 14px; background: {D_SEP};"></span>
      {chip}
      <span style="flex: 1;"></span>
      <button type="button" aria-label="Fit the whole desktop" style="width: 26px; height: 26px; border-radius: 13px; background: {D_CTRL}; display: flex; align-items: center; justify-content: center; color: {D_TITLE}; cursor: pointer;">{svg('fit', 14, 'currentColor', 2)}</button>
      <button type="button" style="height: 26px; padding: 0 11px; border-radius: 13px; background: {D_FILL}; color: #FFFFFF; font-size: 12px; font-weight: 600; display: flex; align-items: center; gap: 5px; cursor: pointer;">{svg('hand', 12, '#FFFFFF', 2)}{action}</button>
    </div>
    <div style="position: absolute; left: {off}px; top: {head_h + 6}px; width: {dw}px; height: {dh}px; overflow: hidden; border-radius: 6px;">
      {desk(dw, dh, 'inbox')}
    </div>
    {ring}
  </div>"""


def board_mac_wide():
    W, H = 1180, 760
    body = f"""
  <div style="position: absolute; inset: 0; background: {D_BG};"></div>
  <div style="position: absolute; left: 0; top: 0; right: 0; height: 52px; display: flex; align-items: center; gap: 8px; padding: 0 12px 0 14px;">
    {traffic()}
    <div style="flex: 1; display: flex; justify-content: center">{mac_tabs()}</div>
    <button aria-label="Search agents" style="flex: none; width: 30px; height: 30px; display: flex; align-items: center; justify-content: center; border-radius: 15px; background: {D_CTRL}; color: #D6D7DD">
      <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.7" aria-hidden="true"><circle cx="7" cy="7" r="4.5"></circle><path d="M10.5 10.5 14 14"></path></svg>
    </button>
  </div>

  <div style="position: absolute; left: 0; top: 52px; width: 300px; bottom: 0; border-right: 1px solid {D_SEP}; overflow: hidden;">
    {mac_hoststrip()}
    <div style="position: absolute; left: 0; right: 0; top: 30px; bottom: 0; overflow: hidden; border-top: 1px solid {D_SEP};">{mac_list()}</div>
  </div>

  <div style="position: absolute; left: 300px; top: 52px; width: 376px; bottom: 0; border-right: 1px solid {D_SEP}; display: flex; flex-direction: column;">
    <div style="height: 44px; display: flex; align-items: center; gap: 9px; padding: 0 14px; border-bottom: 1px solid {D_SEP}; flex: none;">
      <span style="width: 26px; height: 26px; flex: none; border-radius: 8px; background: #3F6B52; display: flex; align-items: center; justify-content: center; font-size: 12px; font-weight: 600; color: {SOFT};">S</span>
      <span style="flex: 1; min-width: 0; display: flex; flex-direction: column;">
        <span style="font-size: 14px; font-weight: 600;">Scout</span>
        <span style="display: flex; align-items: center; gap: 5px; font-size: 11px; color: {D_META};">
          <span style="width: 6px; height: 6px; border-radius: 3px; background: {D_GREEN};"></span>
          <span style="color: {D_GREENT}; font-weight: 600;">Working · 12m</span><span>· Market research</span></span>
      </span>
      <button aria-label="Agent options" style="flex: none; width: 26px; height: 26px; border-radius: 13px; background: {D_CTRL}; display: flex; align-items: center; justify-content: center; color: {D_TITLE}; cursor: pointer;">
        <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" aria-hidden="true">{I['tools']}</svg></button>
    </div>
    {mac_chat_column(376, show_stage=False)}
  </div>

{desk_pane(688, 64, W - 688 - 14, H - 64 - 14)}
"""
    shell = (f'<div style="width: {W}px; height: {H}px; position: relative; overflow: hidden; background: {D_BG}; '
             f'color: {D_TITLE}; font-family: {MAC_FONT}; font-size: 13px; line-height: 1.35;">{body}</div>')
    return head("Cua · Mac wide — agents, thread and the desktop it holds") + shell + \
        script({"$preview": {"width": W, "height": H}}, "  renderVals() { return {}; }")


# --------------------------------------------------------------- 18. iPad --

def board_ipad():
    W, H = 1210, 834
    # ONE list, newest activity first — no status groups.
    rows = [
        ("Mail", "1m", AMBER, "Waiting for you to sign in to Google", AMBER,
         "Inbox triage and replies", "Desktop 2", True, False, "700", 1, False),
        ("Patch", "4m", LIVE, "Working \u00b7 running the test suite", LIVE,
         "Code fixes in lfg", None, False, True, "400", 1, False),
        ("Scout", "12m", LIVE, "Working \u00b7 comparing six supplier sites", LIVE,
         "Market research", "Desktop 1", False, True, "400", 1, True),
        ("Ledger", "1h", "#BF5AF0", "New reply \u00b7 7 receipts filed", SECOND,
         "Expenses and receipts", None, False, False, "700", 1, False),
        ("Archivist", "2d", IDLE, "Ready for your next message", GREY,
         "Reading queue and notes", None, False, False, "400", 1, False),
    ]
    rh = ""
    for name, when, dc, line, lc, about, deskname, ask, live, w, op, sel in rows:
        tint = AGENT_TINT.get(name, "#4A4A52")
        selbg = f'background: {IPAD_SEL}; border-radius: 12px; ' if sel else ''
        border = '' if sel else f'border-bottom: 0.5px solid {HAIR};'
        mark = ''
        if ask:
            mark = (f'<svg style="flex: 0 0 14px;" width="14" height="14" viewBox="0 0 24 24" fill="none" '
                    f'stroke="{AMBER}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" '
                    f'aria-hidden="true">{I["ask"]}<circle cx="12" cy="14.2" r="0.5" fill="{AMBER}"></circle></svg>')
        elif live:
            mark = (f'<span style="width: 7px; height: 7px; flex: 0 0 7px; border-radius: 50%; background: {LIVE}; '
                    f'box-shadow: 0 0 0 3px rgba(48,209,88,0.25);"></span>')
        deskbit = ('' if not deskname else
                   f'<span style="display: inline-flex; align-items: center; gap: 4px;">'
                   f'<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" '
                   f'stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
                   f'{I["desktop"]}</svg>{deskname}</span>')
        rh += (f'<div style="margin: 0 8px; {selbg}display: flex; align-items: flex-start; gap: 11px; padding-left: 12px; opacity: {op};">'
               f'<span style="position: relative; width: 34px; height: 34px; flex: 0 0 34px; margin-top: 12px; '
               f'border-radius: 10px; background: {tint}; display: flex; align-items: center; justify-content: center; '
               f'font-size: 15px; font-weight: 600; color: {SOFT};">{name[0]}'
               f'<span style="position: absolute; right: -1px; bottom: -1px; width: 10px; height: 10px; '
               f'border-radius: 50%; background: {dc}; border: 2.5px solid {RAISED}; box-sizing: content-box;"></span></span>'
               f'<span style="flex: 1 1 auto; min-width: 0; padding: 11px 8px 12px 0; {border} display: flex; flex-direction: column; gap: 2px;">'
               f'<span style="display: flex; align-items: baseline; gap: 8px;">'
               f'<span style="flex: 1 1 auto; min-width: 0; font-size: 17px; line-height: 22px; font-weight: {w}; '
               f'white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{name}</span>'
               f'<span style="font-size: 13px; color: {META};">{when}</span></span>'
               f'<span style="display: flex; align-items: center; gap: 5px; font-size: 15px; line-height: 20px; color: {lc}; min-width: 0;">'
               f'{mark}<span style="white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">{line}</span></span>'
               f'<span style="display: flex; align-items: center; gap: 6px; font-size: 13px; line-height: 18px; '
               f'color: {META}; white-space: nowrap; overflow: hidden;">'
               f'<span style="min-width: 0; overflow: hidden; text-overflow: ellipsis;">{about}</span>{deskbit}</span>'
               f'</span></div>')

    chat_x, chat_w = 348, 400
    desk_x = chat_x + chat_w + 14
    body = f"""
  <aside aria-label="Agents" style="position: absolute; left: 10px; top: 42px; width: 320px; height: 782px; border-radius: 26px; background: {RAISED}; overflow: hidden;">
    <div style="position: absolute; top: 0; left: 0; right: 0; height: 52px; display: flex; align-items: center; padding: 0 4px 0 16px;">
      <span style="flex: 1 1 auto; display: flex; flex-direction: column; gap: 1px;">
        <span style="display: flex; align-items: center; gap: 7px; font-size: 16px; font-weight: 600;">{dot(LIVE)}2 hosts</span>
        <span style="display: flex; align-items: center; gap: 5px; font-size: 12px; color: {META};">
          {svg('desktop', 12, 'currentColor', 1.8)}3 desktops · 1 free</span>
      </span>
      <button aria-label="Search agents" style="width: 44px; height: 44px; display: flex; align-items: center; justify-content: center; padding: 0;">{svg('search', 21, INK, 2)}</button>
      <button aria-label="New agent" style="width: 44px; height: 44px; display: flex; align-items: center; justify-content: center; padding: 0;">{svg('plus', 21, INK, 2.2)}</button>
    </div>
    <div style="position: absolute; top: 60px; left: 0; right: 0; bottom: 0; overflow: hidden; padding-top: 6px;">
      {rh}
    </div>
  </aside>

  <div style="position: absolute; left: {chat_x}px; top: 42px; width: {chat_w}px; height: 782px; border-radius: 26px; background: {RAISED}; overflow: hidden; display: flex; flex-direction: column;">
    <div style="height: 62px; display: flex; align-items: center; gap: 11px; padding: 0 14px; border-bottom: 0.5px solid {HAIR}; flex: none;">
      {monogram('Scout', size=36, status=LIVE, halo=True)}
      <span style="flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 2px;">
        <span style="font-size: 17px; font-weight: 600;">Scout</span>
        <span style="display: flex; align-items: center; gap: 6px; font-size: 12px; color: {GREY};">
          {dot(LIVE, halo=True, size=7)}<span style="color: {LIVE}; font-weight: 600;">Working · 12m</span><span>· Desktop 1</span></span>
      </span>
      {svg('tools', 20, INK)}
    </div>
    <div style="flex: 1 1 auto; min-height: 0; overflow: hidden; display: flex; flex-direction: column; justify-content: flex-end; gap: 13px; padding: 14px 16px;">
      <div style="align-self: flex-end; max-width: 300px; background: {BUBBLE}; color: {BUBBLE_INK}; border-radius: 20px; padding: 9px 14px; font-size: 17px; line-height: 22px;">check what the three suppliers changed on their pricing pages</div>
      <div style="display: flex; align-items: center; gap: 8px; color: {META};">
        {svg('desktop', 15, 'currentColor')}<span style="flex: 1 1 auto; font-size: 14px;">Took Desktop 1 — it was free</span>
      </div>
      <div style="font-size: 17px; line-height: 24px; color: {SOFT};">Two of the three have changed since last week. Panels are up 4%, the other two held.</div>
      <div style="border-radius: 18px; background: {BLACK}; border: 1px solid rgba(255,159,10,0.40); padding: 12px 13px 13px; display: flex; flex-direction: column; gap: 9px;">
        <span style="display: flex; align-items: center; gap: 7px; font-size: 12px; font-weight: 700; letter-spacing: 0.4px; text-transform: uppercase; color: {AMBER_INK};">
          {dot(AMBER, halo=True, size=7)}Waiting for you</span>
        <span style="font-size: 16px; line-height: 21px; font-weight: 600;">Email the panel supplier for a revised quote?</span>
        <span style="font-size: 13px; line-height: 18px; color: {META};">Nothing goes out until you say so.</span>
        <span style="display: flex; gap: 8px; margin-top: 2px;">
          <span style="min-height: 38px; padding: 0 15px; border-radius: 19px; background: {ACCENT}; color: {INK}; font-size: 15px; font-weight: 600; display: flex; align-items: center;">Send it</span>
          <span style="min-height: 38px; padding: 0 15px; border-radius: 19px; background: {CARD}; color: {SOFT}; font-size: 15px; font-weight: 600; display: flex; align-items: center;">Keep as draft</span>
        </span>
      </div>
    </div>
    <div style="margin: 0 12px 14px; height: 84px; border-radius: 22px; background: {BLACK}; border: 0.5px solid {EDGE}; padding: 11px 10px 10px 16px; display: flex; flex-direction: column; justify-content: space-between; flex: none;">
      <span style="font-size: 16px; color: {META};">Message Scout…</span>
      <span style="display: flex; align-items: center; gap: 8px;">
        <span style="height: 26px; padding: 0 10px; border-radius: 13px; background: {CARD}; display: flex; align-items: center; font-size: 12px; color: {SECOND};">Codex gpt-6.1 · High</span>
        <span style="flex: 1 1 auto;"></span>
        <span style="width: 32px; height: 32px; border-radius: 16px; background: {SOFT}; display: flex; align-items: center; justify-content: center;">
          <span style="width: 10px; height: 10px; border-radius: 3px; background: {BLACK};"></span></span>
      </span>
    </div>
  </div>

{desk_pane(desk_x, 42, W - desk_x - 10, 782, radius=26)}
"""
    shell = (f'<div style="width: {W}px; height: {H}px; position: relative; overflow: hidden; background: {BLACK}; '
             f'color: {INK}; font-family: {FONT}; -webkit-font-smoothing: antialiased;">{body}</div>')
    return head("Cua · iPad — agents, thread, desktop") + shell + \
        script({"$preview": {"width": W, "height": H}}, "  renderVals() { return {}; }")


BOARDS = {
    "cua-mac.dc.html": (board_mac, 0, 5056, 400, 860, "Mac · narrow window — agents, then one thread"),
    "cua-mac-wide.dc.html": (board_mac_wide, 480, 5056, 1180, 760, "Mac · wide — agents, thread and the desktop it holds"),
    "cua-ipad.dc.html": (board_ipad, 1740, 5056, 1210, 834, "iPad · agents, thread with an inline approval, desktop"),
}
