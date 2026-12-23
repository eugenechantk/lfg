#!/usr/bin/env python3
"""Row 2 — the thread.

The correction this row carries: a sign-in request and a drafted reply are
MESSAGES, not modals. They sit in the transcript, scroll with it, never cover
it, and never stop the composer or the agent's other work.
"""

from parts import (head, script, phone, svg, dot, monogram, top_bar, status_line,
                   status_dyn, composer, bottom_fade, transcript, bubble, prose,
                   tool_row, tool_group, fact_row, note_row, desk_chip,
                   inline_card, eyebrow, card_btn, desk, I,
                   BLACK, RAISED, CARD, CONTROL, HAIR, EDGE, GLASS, GLASS_EDGE,
                   INK, SOFT, SECOND, GREY, META, DIM, ACCENT, ACCENT_INK,
                   LIVE, AMBER, AMBER_INK, RED, IDLE, STOPPED, BUBBLE, CONTROL_RING)

PV = {"$preview": {"width": 390, "height": 844}}


# --------------------------------------------------------------- the stage --

def desk_thumb(w, h):
    return (f'<span style="display: block; width: {w}px; height: {h}px; border-radius: 7px; overflow: hidden; '
            f'position: relative; background: linear-gradient(150deg, #332A4A, #1A172B);">'
            f'<span style="position: absolute; left: 14%; top: 22%; right: 12%; bottom: 14%; border-radius: 3px; '
            f'background: #202124; border: 0.5px solid rgba(255,255,255,0.12);"></span>'
            f'<span style="position: absolute; left: 14%; top: 22%; right: 12%; height: 5px; '
            f'background: #35363A; border-radius: 3px 3px 0 0;"></span>'
            f'<span style="position: absolute; left: 18%; top: 44%; width: 22%; height: 3px; border-radius: 2px; '
            f'background: #8AB4F8;"></span>'
            f'<span style="position: absolute; left: 18%; top: 56%; width: 46%; height: 3px; border-radius: 2px; '
            f'background: rgba(255,255,255,0.22);"></span></span>')


def stage_collapsed(bottom=134, line="Working · composing a reply", color=LIVE,
                    href="cua-watch.dc.html", label="Desktop 2"):
    """Shown only while the thread actually holds a desktop."""
    return f"""
  <a href="{href}" aria-label="Watch the desktop" style="position: absolute; left: 12px; right: 12px; bottom: {bottom}px; height: 44px; border-radius: 22px; background: {RAISED}; border: 0.5px solid {EDGE}; display: flex; align-items: center; gap: 10px; padding: 0 12px 0 5px; box-sizing: border-box;">
    {desk_thumb(56, 34)}
    <span style="flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 1px;">
      <span style="font-size: 14px; font-weight: 500; color: {SOFT};">{label}</span>
      <span style="display: flex; align-items: center; gap: 5px; font-size: 12px; color: {color}; white-space: nowrap; overflow: hidden;">
        {dot(color, halo=(color == LIVE), size=6)}<span style="overflow: hidden; text-overflow: ellipsis;">{line}</span>
      </span>
    </span>
    <span style="font-size: 14px; font-weight: 600; color: {ACCENT_INK};">Watch</span>
    <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="{DIM}" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['chev_u']}</svg>
  </a>"""


def thread_bar(title="Mail", status_html=None, sub=None):
    return top_bar(title, status_html or status_line(LIVE, "Working · 2m 14s", " · Desktop 2"))


# ---------------------------------------------------------- 6/7. the chat --

def board_chat():
    """A thread with NO desktop. This is the normal case and it shows nothing
    where a desktop would be — no empty frame, no spinner, no reservation.
    Reading mail over the API and writing files needs the agent runtime, not
    a screen."""
    held = [
        bubble("go through this morning\u2019s inbox and draft a reply to the design review thread"),
        prose("I\u2019ll read what came in this morning."),
        note_row("desktop", "Took Desktop 2 \u2014 it was free"),
        tool_group("mail", "Opened Gmail, read 12 messages", [
            "Opened Chrome", "Read 12 messages in Inbox", "Opened \u201cDesign review \u2014 round 3\u201d",
        ]),
        prose("Three need an answer. I\u2019ve written one and left it as a draft \u2014 nothing has been sent."),
        tool_row("edit", "Saved a draft in Gmail"),
    ]
    none = [
        bubble("what changed on the design review thread this week?"),
        prose("Reading it over the mail API \u2014 no screen needed for this."),
        tool_group("mail", "Read 14 messages in the thread", [
            "GET /messages?q=thread:design-review",
            "Fetched 14 message bodies",
            "Diffed against last Friday",
        ], open_key="tool2Open", chev_key="tool2Chevron", toggle="toggleTool2"),
        prose("Two things moved: the row spacing went from 12pt to 8pt, and the header was left alone "
              "after Tuesday. Everything else is the same as Friday."),
        tool_row("file", "Saved the summary to lfg/notes/design-review.md"),
    ]
    body = f"""
  <sc-if value="{{{{isNone}}}}" hint-placeholder-val="{{{{true}}}}">
{transcript(none, bottom=140)}
  </sc-if>
  <sc-if value="{{{{isHeld}}}}" hint-placeholder-val="{{{{false}}}}">
{transcript(held, bottom=186)}
  </sc-if>
{top_bar('Mail', status_dyn())}
{bottom_fade()}
  <sc-if value="{{{{isHeld}}}}" hint-placeholder-val="{{{{false}}}}">
{stage_collapsed()}
  </sc-if>
{composer(placeholder='Message Mail…')}"""
    logic = f"""
  constructor(props) {{ super(props); this.state = {{ tool: false, tool2: false, draft: '' }}; }}
  renderVals() {{
    const v = this.props.desktop || 'none';
    const s = this.state, open = 'M6 9l6 6 6-6', shut = 'M9 6l6 6-6 6';
    const hasText = s.draft.trim().length > 0;
    const line = (c, label, tail) => ({{ dotColor: c, dotHalo: c === '{LIVE}' ? '0 0 0 3px rgba(48,209,88,0.25)' : 'none',
      statusColor: c, statusLabel: label, statusTail: tail }});
    const status = v === 'none'
      ? line('{LIVE}', 'Working \u00b7 18s', ' \u00b7 no desktop needed')
      : line('{LIVE}', 'Working \u00b7 2m 14s', ' \u00b7 Desktop 2');
    return Object.assign({{}}, status, {{
      isNone: v === 'none', isHeld: v === 'held',
      toolOpen: s.tool, toolChevron: s.tool ? open : shut, toggleTool: () => this.setState({{ tool: !s.tool }}),
      tool2Open: s.tool2, tool2Chevron: s.tool2 ? open : shut, toggleTool2: () => this.setState({{ tool2: !s.tool2 }}),
      draft: s.draft, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: !hasText, showSend: hasText, send: () => this.setState({{ draft: '' }})
    }});
  }}"""
    props = dict(PV, desktop={"editor": "enum", "options": ["none", "held"], "default": "none"})
    return head("Cua \u00b7 Thread with Mail \u2014 with and without a desktop") + phone(body) + script(props, logic)


def board_tools():
    """Shared project files vs this agent's own memory, side by side."""
    items = [
        tool_group("mail", "Opened Gmail, read 12 messages", [
            "Opened Chrome", "Read 12 messages in Inbox", "Opened “Design review — round 3”",
        ]),
        fact_row("folder", "Project files · lfg", "Shared with your agents · Patch is editing these too",
                 icon_color=GREY),
        fact_row("file", "Mail’s own memory", "34 notes about people, threads and your tone — private to Mail",
                 icon_color=GREY),
        prose("I took the spacing numbers from the project files, and used your usual sign-off from what I remember."),
        tool_group("file", "Read 2 files", [
            "lfg/.claude/feature/sessions-redesign-s2.md",
            "lfg/ios/LFG/SessionListView.swift",
        ], open_key="tool2Open", chev_key="tool2Chevron", toggle="toggleTool2"),
    ]
    body = f"""
{transcript(items, bottom=186)}
{thread_bar(status_html=status_line(LIVE, 'Working · 2m 40s', ' · Desktop 2'))}
{bottom_fade()}
{stage_collapsed(line='Working · reading the shared files')}
{composer(placeholder='Message Mail…')}"""
    logic = f"""
  constructor(props) {{ super(props); this.state = {{ tool: true, tool2: false, draft: '' }}; }}
  renderVals() {{
    const s = this.state, open = 'M6 9l6 6 6-6', shut = 'M9 6l6 6-6 6';
    const hasText = s.draft.trim().length > 0;
    return {{
      toolOpen: s.tool, toolChevron: s.tool ? open : shut, toggleTool: () => this.setState({{ tool: !s.tool }}),
      tool2Open: s.tool2, tool2Chevron: s.tool2 ? open : shut, toggleTool2: () => this.setState({{ tool2: !s.tool2 }}),
      draft: s.draft, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: !hasText, showSend: hasText, send: () => this.setState({{ draft: '' }})
    }};
  }}"""
    return head("Cua · Shared files vs the agent’s own memory") + phone(body) + script(PV, logic)


# ------------------------------------------- 8. inline sign-in, four states --

SIGNIN_CARD = f"""
    <div style="border-radius: 18px; background: {RAISED}; border: 1px solid {{{{cardEdge}}}}; padding: 13px 14px 14px; display: flex; flex-direction: column; gap: 10px;">
      <div style="display: flex; align-items: center; gap: 7px;">
        <span style="width: 7px; height: 7px; flex: 0 0 7px; border-radius: 50%; background: {{{{eyeDot}}}}; box-shadow: {{{{eyeHalo}}}};"></span>
        <span style="flex: 1 1 auto; font-size: 12px; font-weight: 700; letter-spacing: 0.4px; text-transform: uppercase; color: {{{{eyeColor}}}};">{{{{eyeText}}}}</span>
        <span style="font-size: 12px; color: {META};">{{{{stamp}}}}</span>
      </div>
      <div style="display: flex; flex-direction: column; gap: 4px;">
        <span style="font-size: 17px; line-height: 22px; font-weight: 600;">{{{{title}}}}</span>
        <span style="font-size: 14px; line-height: 19px; color: {SECOND};">{{{{body}}}}</span>
      </div>
      <sc-if value="{{{{showTarget}}}}" hint-placeholder-val="{{{{true}}}}">
        <div style="border-radius: 12px; background: {CARD}; padding: 10px 12px; display: flex; align-items: center; gap: 11px;">
          <span style="width: 28px; height: 28px; flex: 0 0 28px; border-radius: 7px; background: {CONTROL}; font-size: 14px; font-weight: 700; color: {SOFT}; display: flex; align-items: center; justify-content: center;">G</span>
          <span style="flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 1px;">
            <span style="font-size: 15px; font-weight: 500;">accounts.google.com</span>
            <span style="font-size: 12px; color: {META};">Opens Apple’s secure login · Mail never sees what you type</span>
          </span>
        </div>
      </sc-if>
      <sc-if value="{{{{showAction}}}}" hint-placeholder-val="{{{{true}}}}">
        <a href="s2-signin.dc.html" style="min-height: 44px; border-radius: 22px; background: {{{{actionBg}}}}; color: {{{{actionFg}}}}; font-size: 15px; font-weight: 600; display: flex; align-items: center; justify-content: center; gap: 7px;">
          {svg('key', 15, 'currentColor', 2.1)}{{{{actionLabel}}}}</a>
      </sc-if>
      <span style="font-size: 12px; line-height: 17px; color: {META};">{{{{foot}}}}</span>
    </div>"""


def board_signin():
    items = [
        bubble("go through this morning’s inbox and draft a reply to the design review thread"),
        note_row("desktop", "Took Desktop 2 — it was free"),
        prose("Google wants a login before it shows the inbox."),
        SIGNIN_CARD,
        '<sc-if value="{{showAfter}}" hint-placeholder-val="{{false}}">'
        + prose("{{afterText}}") + '</sc-if>',
    ]
    body = f"""
{transcript(items, bottom=186)}
{top_bar('Mail', status_dyn())}
{bottom_fade()}
{stage_collapsed(line='{{deskLine}}', color=AMBER)}
{composer(placeholder='Message Mail…', stop_default=False)}"""
    logic = f"""
  renderVals() {{
    const st = this.props.state || 'waiting';
    const d = (this.state && this.state.draft) || '', has = d.trim().length > 0;
    const line = (c, label, tail) => ({{ dotColor: c, dotHalo: 'none', statusColor: c, statusLabel: label, statusTail: tail }});
    const M = {{
      waiting: {{
        cardEdge: 'rgba(255,159,10,0.40)', eyeDot: '{AMBER}', eyeHalo: '0 0 0 3px rgba(255,159,10,0.22)',
        eyeColor: '{AMBER_INK}', eyeText: 'Waiting for you', stamp: 'asked 1m ago',
        title: 'Sign in to Google', showTarget: true, showAction: true,
        body: 'Mail needs your Google account to read the inbox.',
        actionLabel: 'Sign in on iPhone', actionBg: '{ACCENT}', actionFg: '{INK}',
        foot: 'Only this step is waiting. Mail is carrying on with everything else.',
        showAfter: false, afterText: '',
        deskLine: 'Holding Desktop 2 for your sign-in',
        status: line('{AMBER}', 'Needs you \\u00b7 1m', ' \\u00b7 Desktop 2')
      }},
      answered: {{
        cardEdge: 'rgba(10,132,255,0.40)', eyeDot: '{CONTROL_RING}', eyeHalo: '0 0 0 3px rgba(10,132,255,0.22)',
        eyeColor: '{CONTROL_RING}', eyeText: 'Handing it over', stamp: 'just now',
        title: 'Sign in to Google', showTarget: false, showAction: false,
        body: 'You signed in. Passing it to Mail on Desktop 2\\u2026',
        actionLabel: '', actionBg: '{CARD}', actionFg: '{SOFT}',
        foot: 'Your password stayed in the login sheet. Mail only gets the signed-in session.',
        showAfter: false, afterText: '',
        deskLine: 'Receiving the sign-in',
        status: line('{CONTROL_RING}', 'Signing in \\u00b7 2s', ' \\u00b7 Desktop 2')
      }},
      completed: {{
        cardEdge: '{EDGE}', eyeDot: '{LIVE}', eyeHalo: 'none',
        eyeColor: '{LIVE}', eyeText: 'Signed in', stamp: '9:04 AM',
        title: 'Signed in to Google', showTarget: false, showAction: false,
        body: 'Mail picked it up and carried on from here.',
        actionLabel: '', actionBg: '{CARD}', actionFg: '{SOFT}',
        foot: 'Google stays connected to Mail only. Your other agents can\\u2019t use it.',
        showAfter: true, afterText: 'Twelve messages in. Three need an answer \\u2014 writing the first one now.',
        deskLine: 'Working \\u00b7 composing a reply',
        status: line('{LIVE}', 'Working \\u00b7 20s', ' \\u00b7 Desktop 2')
      }},
      expired: {{
        cardEdge: '{EDGE}', eyeDot: '{META}', eyeHalo: 'none',
        eyeColor: '{META}', eyeText: 'Expired', stamp: '32m ago',
        title: 'Sign-in request expired', showTarget: false, showAction: true,
        body: 'Nobody answered for 30 minutes, so Mail gave Desktop 2 back to the pool.',
        actionLabel: 'Ask Mail to try again', actionBg: '{CARD}', actionFg: '{ACCENT_INK}',
        foot: 'Nothing was signed in and nothing was sent.',
        showAfter: true, afterText: 'I\\u2019ve filed the rest of the inbox in the meantime \\u2014 only the design review thread is still waiting.',
        deskLine: 'No desktop \\u00b7 given back 2m ago',
        status: line('{META}', 'Idle \\u00b7 2m', ' \\u00b7 no desktop')
      }}
    }};
    const m = M[st];
    return Object.assign({{}}, m, m.status, {{
      draft: d, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: false, showSend: true, send: () => this.setState({{ draft: '' }})
    }});
  }}"""
    props = dict(PV, state={"editor": "enum",
                            "options": ["waiting", "answered", "completed", "expired"],
                            "default": "waiting"})
    return head("Cua · Inline sign-in, four states") + phone(body) + script(props, logic)


# ----------------------------------------- 9. inline draft approval, states --

DRAFT_CARD = f"""
    <div style="border-radius: 18px; background: {RAISED}; border: 1px solid {{{{cardEdge}}}}; padding: 13px 14px 14px; display: flex; flex-direction: column; gap: 10px;">
      <div style="display: flex; align-items: center; gap: 7px;">
        <span style="width: 7px; height: 7px; flex: 0 0 7px; border-radius: 50%; background: {{{{eyeDot}}}}; box-shadow: {{{{eyeHalo}}}};"></span>
        <span style="flex: 1 1 auto; font-size: 12px; font-weight: 700; letter-spacing: 0.4px; text-transform: uppercase; color: {{{{eyeColor}}}};">{{{{eyeText}}}}</span>
        <span style="font-size: 12px; color: {META};">{{{{stamp}}}}</span>
      </div>
      <div style="display: flex; flex-direction: column; gap: 4px;">
        <span style="font-size: 17px; line-height: 22px; font-weight: 600;">{{{{title}}}}</span>
        <span style="font-size: 13px; color: {META};">To design review thread · 3 people</span>
      </div>
      <div style="border-radius: 12px; background: {CARD}; padding: 11px 13px; font-size: 14px; line-height: 20px; color: {SECOND};">Thanks both — I’ll tighten the row spacing to 8pt and re-post the board tonight. The header stays as it is for now.</div>
      <sc-if value="{{{{showActions}}}}" hint-placeholder-val="{{{{true}}}}">
        <div style="display: flex; gap: 8px;">
          <button type="button" style="flex: 1 1 auto; min-height: 44px; border-radius: 22px; background: {ACCENT}; color: {INK}; font-size: 15px; font-weight: 600; cursor: pointer;">Send it</button>
          <button type="button" style="min-height: 44px; padding: 0 15px; border-radius: 22px; background: {CARD}; color: {SOFT}; font-size: 15px; font-weight: 600; cursor: pointer;">Edit</button>
          <button type="button" style="min-height: 44px; padding: 0 15px; border-radius: 22px; background: {CARD}; color: {SOFT}; font-size: 15px; font-weight: 600; cursor: pointer;">Keep</button>
        </div>
      </sc-if>
      <span style="font-size: 12px; line-height: 17px; color: {{{{footColor}}}};">{{{{foot}}}}</span>
    </div>"""


def board_confirm():
    items = [
        bubble("go through this morning’s inbox and draft a reply to the design review thread"),
        tool_row("mail", "Opened Gmail, read 12 messages"),
        prose("Here’s the reply I’d send. It’s a draft in Gmail until you say so."),
        DRAFT_CARD,
        '<sc-if value="{{showAfter}}" hint-placeholder-val="{{false}}">' + prose("{{afterText}}") + '</sc-if>',
    ]
    body = f"""
{transcript(items, bottom=186)}
{top_bar('Mail', status_dyn())}
{bottom_fade()}
{stage_collapsed(line='{{deskLine}}', color=AMBER)}
{composer(placeholder='Message Mail…', stop_default=False)}"""
    logic = f"""
  renderVals() {{
    const st = this.props.state || 'waiting';
    const d = (this.state && this.state.draft) || '';
    const line = (c, label, tail) => ({{ dotColor: c, dotHalo: 'none', statusColor: c, statusLabel: label, statusTail: tail }});
    const M = {{
      waiting: {{
        cardEdge: 'rgba(255,159,10,0.40)', eyeDot: '{AMBER}', eyeHalo: '0 0 0 3px rgba(255,159,10,0.22)',
        eyeColor: '{AMBER_INK}', eyeText: 'Draft \\u2014 not sent', stamp: 'ready 40s ago',
        title: 'Re: Design review \\u2014 round 3', showActions: true,
        foot: 'Nothing goes out until you tap Send it.', footColor: '{META}',
        showAfter: false, afterText: '', deskLine: 'Holding Desktop 2 \\u00b7 Gmail is open',
        status: line('{AMBER}', 'Needs you \\u00b7 40s', ' \\u00b7 Desktop 2')
      }},
      answered: {{
        cardEdge: 'rgba(10,132,255,0.40)', eyeDot: '{CONTROL_RING}', eyeHalo: '0 0 0 3px rgba(10,132,255,0.22)',
        eyeColor: '{CONTROL_RING}', eyeText: 'Sending', stamp: 'just now',
        title: 'Re: Design review \\u2014 round 3', showActions: false,
        foot: 'You approved it. Mail is sending it now.', footColor: '{CONTROL_RING}',
        showAfter: false, afterText: '', deskLine: 'Working \\u00b7 sending the reply',
        status: line('{CONTROL_RING}', 'Sending \\u00b7 1s', ' \\u00b7 Desktop 2')
      }},
      completed: {{
        cardEdge: '{EDGE}', eyeDot: '{LIVE}', eyeHalo: 'none',
        eyeColor: '{LIVE}', eyeText: 'Sent', stamp: '9:41 AM',
        title: 'Re: Design review \\u2014 round 3', showActions: false,
        foot: 'Sent at 9:41 AM, exactly as shown above.', footColor: '{META}',
        showAfter: true, afterText: 'That\\u2019s the design review thread done. Two replies left \\u2014 want me to draft those too?',
        deskLine: 'Gave Desktop 2 back',
        status: line('{IDLE}', 'Idle \\u00b7 just now', ' \\u00b7 no desktop')
      }},
      expired: {{
        cardEdge: '{EDGE}', eyeDot: '{META}', eyeHalo: 'none',
        eyeColor: '{META}', eyeText: 'Expired', stamp: 'yesterday',
        title: 'Re: Design review \\u2014 round 3', showActions: true,
        foot: 'This sat for a day, so Mail stopped waiting. It is still a draft in Gmail \\u2014 nothing was sent.',
        footColor: '{META}', showAfter: false, afterText: '', deskLine: 'No desktop \\u00b7 given back yesterday',
        status: line('{META}', 'Idle \\u00b7 1d', ' \\u00b7 no desktop')
      }}
    }};
    const m = M[st];
    return Object.assign({{}}, m, m.status, {{
      draft: d, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: false, showSend: true, send: () => this.setState({{ draft: '' }})
    }});
  }}"""
    props = dict(PV, state={"editor": "enum",
                            "options": ["waiting", "answered", "completed", "expired"],
                            "default": "waiting"})
    return head("Cua · Inline draft approval, four states") + phone(body) + script(props, logic)


# ----------------------------------- 10. one step waits, the rest continues --

def board_parallel():
    """The behaviour the whole inline decision exists for: the sign-in waits,
    and Mail keeps working underneath it."""
    waiting = f"""
    <div style="border-radius: 18px; background: {RAISED}; border: 1px solid rgba(255,159,10,0.40); padding: 12px 13px 13px; display: flex; flex-direction: column; gap: 8px; opacity: 0.92;">
      <div style="display: flex; align-items: center; gap: 7px;">
        {dot(AMBER, halo=True, size=7)}
        <span style="flex: 1 1 auto; font-size: 12px; font-weight: 700; letter-spacing: 0.4px; text-transform: uppercase; color: {AMBER_INK};">Waiting for you</span>
        <span style="font-size: 12px; color: {META};">4m</span>
      </div>
      <span style="font-size: 16px; line-height: 21px; font-weight: 600;">Sign in to Google</span>
      <a href="s2-signin.dc.html" style="align-self: flex-start; min-height: 40px; padding: 0 15px; border-radius: 20px; background: {ACCENT}; color: {INK}; font-size: 15px; font-weight: 600; display: flex; align-items: center; gap: 7px;">
        {svg('key', 15, 'currentColor', 2.1)}Sign in on iPhone</a>
    </div>"""
    items = [
        bubble("triage the inbox and tidy up last week’s receipts folder"),
        waiting,
        prose("That one step is parked until you sign in. Carrying on with the rest."),
        tool_group("folder", "Sorted 38 receipts into last week’s folder", [
            "Renamed 38 files to date + vendor",
            "Moved them into Receipts/2026-10",
            "Flagged 2 duplicates",
        ]),
        note_row("desktop", "Gave Desktop 3 back — the rest needed no screen", color=META),
        prose("Receipts are done. Still holding Desktop 2 for the Google sign-in whenever you get to it."),
    ]
    body = f"""
{transcript(items, bottom=186)}
{top_bar('Mail', status_dyn())}
{bottom_fade()}
{stage_collapsed(line='Holding Desktop 2 for your sign-in', color=AMBER)}
{composer(placeholder='Message Mail…')}"""
    logic = f"""
  renderVals() {{
    const d = (this.state && this.state.draft) || '', has = d.trim().length > 0;
    return {{
      dotColor: '{LIVE}', dotHalo: '0 0 0 3px rgba(48,209,88,0.25)', statusColor: '{LIVE}',
      statusLabel: 'Working \\u00b7 6m', statusTail: ' \\u00b7 1 waiting on you',
      draft: d, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: !has, showSend: has, send: () => this.setState({{ draft: '' }})
    }};
  }}"""
    return head("Cua · One step waits, the rest carries on") + phone(body) + script(PV, logic)


# --------------------------------------------------------------- 11. queued --

def board_queued():
    items = [
        prose("Three need an answer. I’ve written one for the design review thread and left it as a draft."),
        tool_row("edit", "Saved a draft in Gmail"),
    ]
    strip = f"""
  <sc-if value="{{{{isQueued}}}}" hint-placeholder-val="{{{{true}}}}">
    <button onClick="{{{{toggleMenu}}}}" aria-haspopup="menu" aria-expanded="{{{{menuAttr}}}}" aria-label="Queued message options" style="position: absolute; left: 12px; right: 12px; bottom: 186px; height: 32px; border-radius: 16px; background: {{{{rowBg}}}}; backdrop-filter: blur(12px); -webkit-backdrop-filter: blur(12px); padding: 0 10px 0 12px; font: inherit; display: flex; align-items: center; gap: 8px; text-align: left; cursor: pointer;">
      <svg style="flex: 0 0 13px;" width="13" height="13" viewBox="0 0 24 24" fill="none" aria-hidden="true"><circle cx="12" cy="12" r="9" stroke="{CONTROL}" stroke-width="3"></circle><path d="M12 3a9 9 0 0 1 9 9" stroke="{GREY}" stroke-width="3" stroke-linecap="round"></path></svg>
      <span style="flex: 1 1 auto; min-width: 0; font-size: 13px; color: {GREY}; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">also check the calendar thread before you reply</span>
      <svg style="flex: 0 0 16px;" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="{META}" stroke-width="1.8" aria-hidden="true"><circle cx="12" cy="12" r="9"></circle><circle cx="8" cy="12" r="0.9" fill="{META}"></circle><circle cx="12" cy="12" r="0.9" fill="{META}"></circle><circle cx="16" cy="12" r="0.9" fill="{META}"></circle></svg>
    </button>
  </sc-if>
  <sc-if value="{{{{isFailed}}}}" hint-placeholder-val="{{{{false}}}}">
    <button onClick="{{{{toggleMenu}}}}" aria-haspopup="menu" aria-expanded="{{{{menuAttr}}}}" aria-label="Message not sent, options" style="position: absolute; left: 12px; right: 12px; bottom: 186px; height: 32px; border-radius: 16px; background: {{{{rowBg}}}}; backdrop-filter: blur(12px); -webkit-backdrop-filter: blur(12px); padding: 0 10px 0 12px; font: inherit; display: flex; align-items: center; gap: 8px; text-align: left; cursor: pointer;">
      <svg style="flex: 0 0 13px;" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="{RED}" stroke-width="2.4" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="9"></circle><path d="M12 7.5v5"></path><path d="M12 16h.01"></path></svg>
      <span style="flex: 1 1 auto; min-width: 0; font-size: 13px; color: {RED}; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">Not sent · also check the calendar thread first</span>
      <svg style="flex: 0 0 16px;" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="{META}" stroke-width="1.8" aria-hidden="true"><circle cx="12" cy="12" r="9"></circle><circle cx="8" cy="12" r="0.9" fill="{META}"></circle><circle cx="12" cy="12" r="0.9" fill="{META}"></circle><circle cx="16" cy="12" r="0.9" fill="{META}"></circle></svg>
    </button>
  </sc-if>"""
    menu = f"""
  <sc-if value="{{{{menuOpen}}}}" hint-placeholder-val="{{{{true}}}}">
    <button aria-label="Close menu" onClick="{{{{toggleMenu}}}}" style="position: absolute; left: 0; right: 0; top: 0; bottom: 228px; padding: 0; background: transparent; cursor: default;"></button>
    <div role="menu" style="position: absolute; right: 12px; bottom: 226px; width: 256px; border-radius: 16px; background: rgba(44,44,46,0.97); box-shadow: 0 12px 40px rgba(0,0,0,0.6); overflow: hidden;">
      <button role="menuitem" type="button" style="width: 100%; border-bottom: 0.5px solid #48484A; font: inherit; color: {INK}; display: flex; align-items: center; gap: 10px; padding: 10px 16px; text-align: left; cursor: pointer;">
        <span style="flex: 1 1 auto; display: flex; flex-direction: column;"><span style="font-size: 17px;">{{{{firstLabel}}}}</span><span style="font-size: 13px; color: {GREY};">{{{{firstSub}}}}</span></span>
        {svg('send', 18, 'currentColor', 2)}
      </button>
      <button role="menuitem" type="button" style="width: 100%; border-bottom: 0.5px solid #48484A; font: inherit; font-size: 17px; color: {INK}; display: flex; align-items: center; gap: 10px; padding: 11px 16px; text-align: left; cursor: pointer;">
        <span style="flex: 1 1 auto;">Edit</span>{svg('edit', 17, 'currentColor', 2)}
      </button>
      <button role="menuitem" type="button" style="width: 100%; font: inherit; font-size: 17px; color: {RED}; display: flex; align-items: center; gap: 10px; padding: 11px 16px; text-align: left; cursor: pointer;">
        <span style="flex: 1 1 auto;">Remove</span>
        <svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 7h14M10 7V4h4v3M7 7l1 13h8l1-13"></path></svg>
      </button>
    </div>
  </sc-if>"""
    body = f"""
{transcript(items, bottom=228)}
{top_bar('Mail', status_dyn())}
{bottom_fade()}
{strip}
{stage_collapsed()}
{composer(placeholder='Message Mail…')}
{menu}"""
    logic = f"""
  constructor(props) {{ super(props); this.state = {{ menu: true, draft: '' }}; }}
  renderVals() {{
    const kind = this.props.state || 'queued';
    const s = this.state, hasText = s.draft.trim().length > 0;
    const live = {{ dotColor: '{LIVE}', dotHalo: '0 0 0 3px rgba(48,209,88,0.25)', statusColor: '{LIVE}',
      statusLabel: 'Working \\u00b7 3m 40s', statusTail: ' \\u00b7 1 queued \\u00b7 Desktop 2' }};
    const dead = {{ dotColor: '{RED}', dotHalo: 'none', statusColor: '{RED}',
      statusLabel: 'Pro offline \\u00b7 2m', statusTail: ' \\u00b7 1 not sent' }};
    return Object.assign({{}}, kind === 'queued' ? live : dead, {{
      isQueued: kind === 'queued', isFailed: kind === 'failed',
      rowBg: s.menu ? 'rgba(118,118,128,0.40)' : 'rgba(118,118,128,0.22)',
      menuOpen: s.menu, menuAttr: s.menu ? 'true' : 'false',
      toggleMenu: () => this.setState({{ menu: !s.menu }}),
      firstLabel: kind === 'queued' ? 'Send now' : 'Try again',
      firstSub: kind === 'queued' ? 'Stops the current step first' : 'Pro has to be reachable',
      draft: s.draft, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: !hasText, showSend: hasText, send: () => this.setState({{ draft: '' }})
    }});
  }}"""
    props = dict(PV, state={"editor": "enum", "options": ["queued", "failed"], "default": "queued"})
    return head("Cua · Queued and not-sent") + phone(body) + script(props, logic)


BOARDS = {
    "cua-chat.dc.html": (board_chat, 0, 1264, 390, 844, "Phone · the thread, agent working"),
    "cua-tools.dc.html": (board_tools, 470, 1264, 390, 844, "Phone · shared project files vs the agent’s own memory"),
    "cua-signin.dc.html": (board_signin, 940, 1264, 390, 844, "Phone · inline sign-in — waiting, handing over, signed in, expired"),
    "cua-confirm.dc.html": (board_confirm, 1410, 1264, 390, 844, "Phone · inline draft — waiting, sending, sent, expired"),
    "cua-parallel.dc.html": (board_parallel, 1880, 1264, 390, 844, "Phone · one step waits for you, the rest carries on"),
    "cua-queued.dc.html": (board_queued, 2350, 1264, 390, 844, "Phone · queued and not-sent, soft strip"),
}
