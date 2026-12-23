#!/usr/bin/env python3
"""Row 3 — opening, waiting for, watching, taking and releasing a desktop.

A desktop is asked for only when the next action needs one. Everything about
getting one is narrated in the transcript: a quiet line when it is easy, a
card only when it costs you time or fails. Nothing here is a blocking sheet.
"""

from parts import (head, script, phone, svg, dot, monogram, top_bar, status_line,
                   BOOT_CSS, spinner,
                   status_dyn, composer, bottom_fade, transcript, bubble, prose,
                   tool_row, note_row, desk, I,
                   BLACK, RAISED, CARD, CONTROL, HAIR, EDGE, GLASS, GLASS_EDGE,
                   INK, SOFT, SECOND, GREY, META, DIM, ACCENT, ACCENT_INK,
                   LIVE, AMBER, AMBER_INK, RED, IDLE, STOPPED, CONTROL_RING)

PV = {"$preview": {"width": 390, "height": 844}}


# ------------------------------------------------------------ the strip --

def stage_strip():
    """Drawn only when the thread HOLDS a desktop. While one is booting there
    is no strip at all — the inline card in the transcript is the only
    loading state, so nothing shows a picture of a desktop that isn't up."""
    return f"""
  <sc-if value="{{{{hasDesk}}}}" hint-placeholder-val="{{{{true}}}}">
    <a href="cua-watch.dc.html" aria-label="Watch the desktop" style="position: absolute; left: 12px; right: 12px; bottom: 134px; height: 44px; border-radius: 22px; background: {RAISED}; border: 0.5px solid {EDGE}; display: flex; align-items: center; gap: 10px; padding: 0 12px 0 5px; box-sizing: border-box;">
      <span style="display: block; width: 56px; height: 34px; border-radius: 7px; overflow: hidden; position: relative; background: linear-gradient(150deg, #332A4A, #1A172B);">
        <span style="position: absolute; left: 14%; top: 22%; right: 12%; bottom: 14%; border-radius: 3px; background: #202124; border: 0.5px solid rgba(255,255,255,0.12);"></span>
        <span style="position: absolute; left: 18%; top: 44%; width: 22%; height: 3px; border-radius: 2px; background: #8AB4F8;"></span>
      </span>
      <span style="flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 1px;">
        <span style="font-size: 14px; font-weight: 500; color: {SOFT};">{{{{deskLabel}}}}</span>
        <span style="display: flex; align-items: center; gap: 5px; font-size: 12px; color: {{{{deskColor}}}}; white-space: nowrap; overflow: hidden;">
          <span style="width: 6px; height: 6px; flex: 0 0 6px; border-radius: 50%; background: {{{{deskColor}}}};"></span>
          <span style="overflow: hidden; text-overflow: ellipsis;">{{{{deskLine}}}}</span>
        </span>
      </span>
      <span style="font-size: 14px; font-weight: 600; color: {ACCENT_INK};">Watch</span>
      <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="{DIM}" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['chev_u']}</svg>
    </a>
  </sc-if>"""


def stage_card(inner, border=EDGE):
    return (f'<div style="border-radius: 18px; background: {RAISED}; border: 1px solid {border}; '
            f'padding: 13px 14px 14px; display: flex; flex-direction: column; gap: 10px;">{inner}</div>')


def eyebrow_tokens():
    return (f'<div style="display: flex; align-items: center; gap: 7px;">'
            f'<span style="width: 7px; height: 7px; flex: 0 0 7px; border-radius: 50%; '
            f'background: {{{{eyeDot}}}}; box-shadow: {{{{eyeHalo}}}};"></span>'
            f'<span style="flex: 1 1 auto; font-size: 12px; font-weight: 700; letter-spacing: 0.4px; '
            f'text-transform: uppercase; color: {{{{eyeColor}}}};">{{{{eyeText}}}}</span>'
            f'<span style="font-size: 12px; color: {META};">{{{{stamp}}}}</span></div>')


# ------------------------------------------------- 12. opening a desktop --

def board_alloc():
    """Getting a desktop. Nothing here asks permission: the agent needs a
    screen, so it takes one or starts one after the capacity checks, and the
    thread says so while it happens.

    The boot card is indeterminate on purpose. There is no percentage, no
    predicted finish, and no memory or VM detail — those belong in the wait
    state, where they explain a delay you can actually feel.
    """
    # The boot card sits exactly where the live strip will sit, above the
    # bottom fade, so the loading state becomes the strip rather than being
    # replaced by something somewhere else.
    boot = f"""
  <sc-if value="{{{{isBooting}}}}" hint-placeholder-val="{{{{false}}}}">
    <div role="status" aria-live="polite" style="position: absolute; left: 12px; right: 12px; bottom: 134px; z-index: 3; border-radius: 18px; background: {RAISED}; border: 1px solid {EDGE}; padding: 12px 13px 13px; display: flex; flex-direction: column; gap: 9px;">
      <div style="display: flex; align-items: center; gap: 10px;">
        {spinner(18)}
        <span style="flex: 1 1 auto; min-width: 0; font-size: 16px; line-height: 21px; font-weight: 500; color: {SOFT};">{{{{bootTitle}}}}</span>
        <span style="flex: 0 0 auto; font-size: 13px; color: {META}; font-variant-numeric: tabular-nums;">{{{{elapsed}}}}</span>
      </div>
      <div style="display: flex; align-items: center; gap: 10px;">
        <span style="flex: 1 1 auto; min-width: 0; font-size: 13px; line-height: 18px; color: {META};">{{{{bootNote}}}}</span>
        <button type="button" style="flex: 0 0 auto; min-height: 34px; padding: 0 14px; border-radius: 17px; background: {CARD}; color: {SOFT}; font-size: 14px; font-weight: 600; cursor: pointer;">Cancel</button>
      </div>
    </div>
  </sc-if>"""
    quiet = f"""
    <sc-if value="{{{{isQuiet}}}}" hint-placeholder-val="{{{{true}}}}">
      <div style="display: flex; align-items: center; gap: 8px; padding: 1px 0; color: {META};">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['desktop']}</svg>
        <span style="flex: 1 1 auto; font-size: 14px; line-height: 19px;">{{{{quietText}}}}</span>
      </div>
    </sc-if>"""
    items = [
        bubble("check what the three suppliers changed on their pricing pages"),
        prose("{{lead}}"),
        quiet,
        '<sc-if value="{{showAfter}}" hint-placeholder-val="{{true}}">' + prose("{{afterText}}") + '</sc-if>',
    ]
    body = f"""
{transcript(items, bottom='{{transcriptBottom}}')}
{top_bar('Scout', status_dyn())}
{bottom_fade()}
{boot}
{stage_strip()}
{composer(placeholder='Message Scout…', stop_default=False)}"""
    logic = f"""
  renderVals() {{
    const st = this.props.state || 'starting';
    const d = (this.state && this.state.draft) || '';
    const line = (c, label, tail) => ({{ dotColor: c, dotHalo: 'none', statusColor: c, statusLabel: label, statusTail: tail }});
    const LEAD = 'That needs a browser, so I\u2019m getting a desktop.';
    // Elapsed time only. No estimate, no bar, no percentage \u2014 a boot takes
    // as long as it takes, and the numbers here are sample elapsed times.
    const booting = (title, note, elapsed, statusLabel) => ({{
      isQuiet: false, isBooting: true, lead: LEAD,
      bootTitle: title, bootNote: note, elapsed,
      showAfter: false, afterText: '', transcriptBottom: '226',
      hasDesk: false, deskLabel: '', deskLine: '', deskColor: '{META}',
      status: line('{IDLE}', statusLabel, ' \u00b7 Pro')
    }});
    const holding = (quietText, label, deskLine, afterText, statusLabel) => ({{
      isQuiet: true, isBooting: false, lead: LEAD,
      quietText, showAfter: true, afterText, transcriptBottom: '186',
      hasDesk: true, deskLabel: label, deskLine, deskColor: '{LIVE}',
      status: line('{LIVE}', statusLabel, ' \u00b7 ' + label)
    }});
    const M = {{
      getting: booting('Finding a desktop for Scout\u2026',
        'Nothing else is paused, and your other agents keep working.',
        '2s', 'Getting a desktop \u00b7 2s'),
      starting: booting('Starting a desktop for Scout\u2026',
        'Keep typing \u2014 I\u2019ll pick your message up when it\u2019s up.',
        '12s', 'Starting a desktop \u00b7 12s'),
      connecting: booting('Connecting to the desktop\u2026',
        'Almost there. Nothing has opened on it yet.',
        '19s', 'Connecting \u00b7 19s'),
      returned: Object.assign(booting('Starting a desktop for Scout\u2026',
        'Still the same request you started earlier \u2014 coming back here didn\u2019t begin another.',
        '1m 04s', 'Starting a desktop \u00b7 1m 04s'), {{ showAfter: false, transcriptBottom: '253' }}),
      ready: holding('Desktop 4 is ready', 'Desktop 4',
        'Working \u00b7 reading pricing pages',
        'Opened all three pricing pages. Two have changed since last week.',
        'Working \u00b7 6s'),
      reuse: holding('Took Desktop 3 \u2014 it was free', 'Desktop 3',
        'Working \u00b7 reading pricing pages',
        'Opened all three pricing pages. Two have changed since last week.',
        'Working \u00b7 20s'),
      switch: Object.assign(holding(
        'Moved to Desktop 1 \u2014 Desktop 3 was needed for a sign-in. Nothing in our conversation changed.',
        'Desktop 1', 'Working \u00b7 reading pricing pages',
        'Re-opened the three pricing pages on the new desktop. Same place as before.',
        'Working \u00b7 3m'), {{ lead: 'Carrying on where I left off.' }})
    }};
    const m = M[st];
    return Object.assign({{}}, m, m.status, {{
      draft: d, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: false, showSend: true, send: () => this.setState({{ draft: '' }})
    }});
  }}"""
    props = dict(PV, state={"editor": "enum",
                            "options": ["getting", "starting", "connecting", "returned",
                                        "ready", "reuse", "switch"],
                            "default": "starting"})
    return head("Cua \u00b7 Getting a desktop", BOOT_CSS) + phone(body) + script(props, logic)


# ------------------------------------------------- 13. when it cannot yet --

def board_wait():
    """The three ways opening a desktop does not happen immediately. All
    inline: the composer stays live and independent work keeps running."""
    ledger = f"""
      <sc-if value="{{{{hasLedger}}}}" hint-placeholder-val="{{{{true}}}}">
        <div style="border-radius: 12px; background: {CARD}; padding: 10px 12px; display: flex; flex-direction: column; gap: 6px;">
          <sc-for list="{{{{ledger}}}}" as="l" hint-placeholder-count="5">
            <span style="display: flex; align-items: baseline; gap: 8px; border-top: {{{{l.rule}}}};  padding-top: {{{{l.pad}}}};">
              <span style="flex: 1 1 auto; min-width: 0; font-size: 13px; color: {{{{l.color}}}};">{{{{l.label}}}}</span>
              <span style="flex: 0 0 auto; font-size: 13px; font-weight: {{{{l.weight}}}}; font-variant-numeric: tabular-nums; color: {{{{l.color}}}};">{{{{l.value}}}}</span>
            </span>
          </sc-for>
        </div>
      </sc-if>"""
    buttons = f"""
      <sc-if value="{{{{hasButtons}}}}" hint-placeholder-val="{{{{true}}}}">
        <div style="display: flex; gap: 8px;">
          <button type="button" style="flex: 1 1 auto; min-height: 44px; border-radius: 22px; background: {{{{primaryBg}}}}; color: {{{{primaryFg}}}}; font-size: 15px; font-weight: 600; cursor: pointer;">{{{{primary}}}}</button>
          <button type="button" style="min-height: 44px; padding: 0 16px; border-radius: 22px; background: {CARD}; color: {SOFT}; font-size: 15px; font-weight: 600; cursor: pointer;">{{{{secondary}}}}</button>
        </div>
      </sc-if>"""
    card = stage_card(eyebrow_tokens() + '''
      <div style="display: flex; flex-direction: column; gap: 4px;">
        <span style="font-size: 17px; line-height: 22px; font-weight: 600;">{{title}}</span>
        <span style="font-size: 14px; line-height: 19px; color: ''' + SECOND + ''';">{{body}}</span>
      </div>''' + ledger + buttons + '''
      <span style="font-size: 12px; line-height: 17px; color: ''' + META + ''';">{{foot}}</span>''',
                      border='{{cardEdge}}')
    items = [
        bubble("check what the three suppliers changed on their pricing pages"),
        prose("{{lead}}"),
        card,
        prose("{{afterText}}"),
        '<sc-if value="{{hasWork}}" hint-placeholder-val="{{true}}">'
        + tool_row("file", "Pulled last week’s saved prices from the project files") + '</sc-if>',
    ]
    body = f"""
{transcript(items, bottom=140)}
{top_bar('Scout', status_dyn())}
{bottom_fade()}
{composer(placeholder='Message Scout…', stop_default=False)}"""
    logic = f"""
  renderVals() {{
    const st = this.props.state || 'memory';
    const d = (this.state && this.state.draft) || '';
    const line = (c, label, tail) => ({{ dotColor: c, dotHalo: 'none', statusColor: c, statusLabel: label, statusTail: tail }});
    const L = (label, value, o) => Object.assign({{
      label, value, color: '{SECOND}', weight: '400', rule: '0', pad: '0' }}, o || {{}});
    const M = {{
      memory: {{
        cardEdge: 'rgba(255,159,10,0.40)', eyeDot: '{AMBER}', eyeHalo: '0 0 0 3px rgba(255,159,10,0.22)',
        eyeColor: '{AMBER_INK}', eyeText: 'Waiting for a desktop', stamp: '40s',
        lead: 'That needs a browser, so I\\u2019m getting a desktop.',
        title: 'Pro needs to keep 4 GB free',
        body: 'All three desktops are busy, and starting another would take Pro under its floor. I\\u2019ll start one the moment there\\u2019s room.',
        hasLedger: true,
        ledger: [
          L('Free on Pro now', '6.1 GB'),
          L('Held for a desktop already starting', '\\u22121.0 GB', {{ color: '{META}' }}),
          L('This desktop needs about', '\\u22122.1 GB', {{ color: '{META}' }}),
          L('Would leave', '3.0 GB', {{ color: '{AMBER_INK}', weight: '600',
            rule: '0.5px solid ' + '{EDGE}', pad: '7px' }}),
          L('Must stay free', '4.0 GB', {{ color: '{META}' }})
        ],
        hasButtons: true, primary: 'Keep waiting', primaryBg: '{CARD}', primaryFg: '{SOFT}',
        secondary: 'Cancel',
        foot: 'I\\u2019ll try again when a desktop is given back or memory frees up. There are two requests ahead of you.',
        afterText: 'Nothing is stuck \\u2014 here\\u2019s what I can do without a screen.',
        hasWork: true,
        status: line('{AMBER}', 'Waiting for a desktop \\u00b7 40s', ' \\u00b7 2 ahead')
      }},
      startfail: {{
        cardEdge: 'rgba(255,69,58,0.30)', eyeDot: '{RED}', eyeHalo: 'none',
        eyeColor: '{RED}', eyeText: 'Couldn\\u2019t start a desktop', stamp: '1m ago',
        lead: 'That needs a browser, so I\\u2019m getting a desktop.',
        title: 'Desktop 4 never finished starting',
        body: 'It came up but its tools never answered, so I stopped it. Nothing is still held for it.',
        hasLedger: false, ledger: [],
        hasButtons: true, primary: 'Try again', primaryBg: '{ACCENT}', primaryFg: '{INK}',
        secondary: 'Not now',
        foot: 'Nothing you asked for was lost, and nothing was sent.',
        afterText: 'I\\u2019ll keep going on the parts that don\\u2019t need a screen meanwhile.',
        hasWork: true,
        status: line('{RED}', 'Couldn\\u2019t start a desktop \\u00b7 1m', ' \\u00b7 Pro')
      }},
      offline: {{
        cardEdge: 'rgba(255,159,10,0.40)', eyeDot: '{AMBER}', eyeHalo: '0 0 0 3px rgba(255,159,10,0.22)',
        eyeColor: '{AMBER_INK}', eyeText: 'Host offline', stamp: '14m',
        lead: 'That needs a browser, so I\\u2019m getting a desktop.',
        title: 'Air is offline, so I used Pro',
        body: 'Air\\u2019s desktop can\\u2019t be reached. I took one on Pro instead. Files you shared from Air aren\\u2019t readable until it\\u2019s back.',
        hasLedger: false, ledger: [],
        hasButtons: false, primary: '', primaryBg: '{CARD}', primaryFg: '{SOFT}', secondary: '',
        foot: 'Our conversation is unaffected.',
        afterText: 'Two of the three pricing pages are done. The third needs a file from Air, so I\\u2019ve left it.',
        hasWork: false,
        status: line('{LIVE}', 'Working \\u00b7 1m', ' \\u00b7 Desktop 1 \\u00b7 Air offline')
      }}
    }};
    const m = M[st];
    return Object.assign({{}}, m, m.status, {{
      draft: d, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: false, showSend: true, send: () => this.setState({{ draft: '' }})
    }});
  }}"""
    props = dict(PV, state={"editor": "enum", "options": ["memory", "startfail", "offline"],
                            "default": "memory"})
    return head("Cua · When a desktop has to wait") + phone(body) + script(props, logic)


# ------------------------------------------------------------ 14. watching --

def stage_expanded(bottom=134, variant="compose", overlay="", controller="Mail"):
    return f"""
  <div style="position: absolute; left: 12px; right: 12px; bottom: {bottom}px; height: 229px; border-radius: 20px; overflow: hidden; border: 0.5px solid {EDGE}; background: {RAISED};">
    {desk(366, 229, variant)}
    <a href="cua-chat.dc.html" aria-label="Collapse the desktop" style="position: absolute; top: 8px; right: 8px; width: 30px; height: 30px; border-radius: 15px; background: rgba(0,0,0,0.5); backdrop-filter: blur(10px); -webkit-backdrop-filter: blur(10px); display: flex; align-items: center; justify-content: center;">
      <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="{INK}" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{I['chev_d']}</svg>
    </a>
    <span style="position: absolute; top: 8px; left: 8px; height: 26px; padding: 0 9px 0 5px; border-radius: 13px; background: rgba(0,0,0,0.55); backdrop-filter: blur(10px); -webkit-backdrop-filter: blur(10px); display: flex; align-items: center; gap: 6px; font-size: 12px; font-weight: 600; color: {SOFT};">
      {monogram(controller, size=18, radius=5)}{controller} is driving</span>
    <div style="position: absolute; left: 0; right: 0; bottom: 0; height: 46px; background: rgba(0,0,0,0.58); backdrop-filter: blur(14px); -webkit-backdrop-filter: blur(14px); display: flex; align-items: center; gap: 8px; padding: 0 8px 0 12px;">
      {dot(LIVE, halo=True, size=7)}
      <span style="flex: 1 1 auto; min-width: 0; font-size: 13px; color: {SOFT}; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;">Desktop 2 · composing a reply</span>
      <a href="cua-handoff.dc.html" style="height: 32px; padding: 0 13px; border-radius: 16px; background: {ACCENT}; color: {INK}; font-size: 14px; font-weight: 600; display: flex; align-items: center; gap: 6px;">
        {svg('hand', 14, 'currentColor', 1.9)}Take control</a>
    </div>
    {overlay}
  </div>"""


def board_watch():
    items = [
        prose("I’ve written one for the design review thread and left it as a draft — nothing has been sent."),
        tool_row("edit", "Saved a draft in Gmail"),
    ]
    body = f"""
{transcript(items, bottom=379)}
{top_bar('Mail', status_line(LIVE, 'Working · 3m 02s', ' · Desktop 2'))}
{bottom_fade(h=250, start=16)}
{stage_expanded()}
{composer(placeholder='Message Mail…')}"""
    logic = """
  renderVals() {
    const d = (this.state && this.state.draft) || '', has = d.trim().length > 0;
    return { draft: d, onType: (e) => this.setState({ draft: e.target.value }),
      showStop: !has, showSend: has, send: () => this.setState({ draft: '' }) };
  }"""
    return head("Cua · Watching, with who is driving") + phone(body) + script(PV, logic)


# ------------------------------------------------------------- 15. handoff --

def board_handoff():
    overlay = f"""
    <div style="position: absolute; inset: 0; background: {{{{scrim}}}}; display: flex; align-items: center; justify-content: center; padding: 0 18px;">
      <div style="display: flex; flex-direction: column; align-items: center; gap: 9px; text-align: center;">
        <sc-if value="{{{{isSpin}}}}" hint-placeholder-val="{{{{true}}}}">
          <svg width="34" height="34" viewBox="0 0 24 24" fill="none" aria-hidden="true">
            <circle cx="12" cy="12" r="9" stroke="rgba(255,255,255,0.22)" stroke-width="2.6"></circle>
            <path d="M12 3a9 9 0 0 1 9 9" stroke="{ACCENT_INK}" stroke-width="2.6" stroke-linecap="round"></path></svg>
        </sc-if>
        <sc-if value="{{{{isHand}}}}" hint-placeholder-val="{{{{false}}}}">
          <span style="width: 38px; height: 38px; border-radius: 19px; background: {CONTROL_RING}; display: flex; align-items: center; justify-content: center;">
            {svg('hand', 20, '#FFFFFF', 2.2)}</span>
        </sc-if>
        <sc-if value="{{{{isWarn}}}}" hint-placeholder-val="{{{{false}}}}">
          {svg('warn', 34, RED, 2)}
        </sc-if>
        <span style="font-size: 17px; font-weight: 600; color: {INK};">{{{{title}}}}</span>
        <span style="font-size: 13px; line-height: 18px; color: {SECOND};">{{{{body}}}}</span>
        <span style="display: flex; gap: 8px; margin-top: 4px;">
          <sc-if value="{{{{hasPrimary}}}}" hint-placeholder-val="{{{{false}}}}">
            <a href="{{{{primaryHref}}}}" style="height: 34px; padding: 0 15px; border-radius: 17px; background: {ACCENT}; color: {INK}; font-size: 14px; font-weight: 600; display: flex; align-items: center;">{{{{primary}}}}</a>
          </sc-if>
          <a href="cua-watch.dc.html" style="height: 34px; padding: 0 15px; border-radius: 17px; background: rgba(255,255,255,0.14); color: {SOFT}; font-size: 14px; font-weight: 600; display: flex; align-items: center;">{{{{secondary}}}}</a>
        </span>
      </div>
    </div>"""
    stage = f"""
  <div style="position: absolute; left: 12px; right: 12px; bottom: 134px; height: 229px; border-radius: 20px; overflow: hidden; border: 0.5px solid {EDGE}; background: {RAISED};">
    {desk(366, 229, 'compose')}
    <div style="position: absolute; left: 0; right: 0; bottom: 0; height: 46px; background: rgba(0,0,0,0.58); backdrop-filter: blur(14px); -webkit-backdrop-filter: blur(14px); display: flex; align-items: center; gap: 8px; padding: 0 12px;">
      <span style="width: 7px; height: 7px; flex: 0 0 7px; border-radius: 50%; background: {{{{footDotColor}}}};"></span>
      <span style="flex: 1 1 auto; min-width: 0; font-size: 13px; color: {SOFT};">{{{{footText}}}}</span>
    </div>
    {overlay}
  </div>"""
    items = [prose("I’ve written one for the design review thread and left it as a draft in Gmail.")]
    body = f"""
{transcript(items, bottom=379)}
{top_bar('Mail', status_dyn())}
{bottom_fade(h=250, start=16)}
{stage}
{composer(placeholder='Message Mail…')}"""
    logic = f"""
  renderVals() {{
    const st = this.props.state || 'pausing';
    const d = (this.state && this.state.draft) || '', has = d.trim().length > 0;
    const line = (c, label, tail) => ({{ dotColor: c, dotHalo: 'none', statusColor: c, statusLabel: label, statusTail: tail }});
    const M = {{
      pausing: {{
        mark: 'spin', title: 'Pausing Mail',
        body: 'Finishing the step it is on, so it does not fight you for the mouse.',
        primary: '', primaryHref: '#', secondary: 'Cancel', scrim: 'rgba(0,0,0,0.62)',
        footDotColor: '{AMBER}', footText: 'Desktop 2 \\u00b7 Mail is pausing',
        status: line('{AMBER}', 'Pausing \\u00b7 2s', ' \\u00b7 Desktop 2')
      }},
      ready: {{
        mark: 'hand', title: 'You have Desktop 2',
        body: 'Mail is paused. No other agent can take this desktop until you tap Done.',
        primary: 'Open full screen', primaryHref: 'cua-control.dc.html', secondary: 'Not now',
        scrim: 'rgba(0,0,0,0.55)',
        footDotColor: '{CONTROL_RING}', footText: 'Desktop 2 \\u00b7 you are driving',
        status: line('{CONTROL_RING}', 'You have control', ' \\u00b7 Mail paused')
      }},
      disconnected: {{
        mark: 'warn', title: 'Lost the picture',
        body: 'Desktop 2 is still running and still yours. Only the live view dropped.',
        primary: 'Try again', primaryHref: 'cua-handoff.dc.html', secondary: 'Back to chat',
        scrim: 'rgba(0,0,0,0.74)',
        footDotColor: '{RED}', footText: 'No picture \\u00b7 last frame 8s ago',
        status: line('{RED}', 'Desktop unreachable \\u00b7 8s', ' \\u00b7 still yours')
      }},
      reconnecting: {{
        mark: 'spin', title: 'Reconnecting\\u2026',
        body: 'Attempt 2 of 5. The desktop stays held for you while this runs.',
        primary: '', primaryHref: '#', secondary: 'Back to chat', scrim: 'rgba(0,0,0,0.70)',
        footDotColor: '{AMBER}', footText: 'Reconnecting \\u00b7 Desktop 2 still yours',
        status: line('{AMBER}', 'Reconnecting \\u00b7 11s', ' \\u00b7 Desktop 2')
      }},
      resumed: {{
        mark: 'hand', title: 'Mail has it again',
        body: 'Your message went through, so control went back to Mail and the desktop rejoined the pool.',
        primary: 'Take control', primaryHref: 'cua-handoff.dc.html', secondary: 'Watch',
        scrim: 'rgba(0,0,0,0.55)',
        footDotColor: '{LIVE}', footText: 'Desktop 2 \\u00b7 Mail is driving',
        status: line('{LIVE}', 'Working \\u00b7 1s', ' \\u00b7 Desktop 2')
      }}
    }};
    const m = M[st];
    return Object.assign({{}}, m, m.status, {{
      isSpin: m.mark === 'spin', isHand: m.mark === 'hand', isWarn: m.mark === 'warn',
      hasPrimary: !!m.primary,
      draft: d, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: !has, showSend: has, send: () => this.setState({{ draft: '' }})
    }});
  }}"""
    props = dict(PV, state={"editor": "enum",
                            "options": ["pausing", "ready", "disconnected", "reconnecting", "resumed"],
                            "default": "pausing"})
    return head("Cua · Taking the desktop over") + phone(body) + script(props, logic)


# ------------------------------------------------- 16. giving it back --

def board_stopped():
    """Releasing is quiet and costs the thread nothing. A later request may
    get a different desktop, and says so."""
    items = [
        bubble("find the three cheapest vendors for the booth panels"),
        prose("Shortlist is in the project files — three vendors, with the quotes."),
        '<sc-if value="{{isReleased}}" hint-placeholder-val="{{true}}">'
        + note_row("desktop", "Gave Desktop 3 back — nothing left that needs a screen")
        + '</sc-if>',
        '<sc-if value="{{isAgain}}" hint-placeholder-val="{{false}}">'
        + note_row("desktop", "Gave Desktop 3 back — nothing left that needs a screen")
        + '</sc-if>',
        '<sc-if value="{{isAgain}}" hint-placeholder-val="{{false}}">'
        + bubble("now open the second vendor’s portal and download the spec sheet")
        + '</sc-if>',
        '<sc-if value="{{isAgain}}" hint-placeholder-val="{{false}}">'
        + note_row("desktop", "Took Desktop 1 this time — Desktop 3 went to Ledger while we were talking")
        + '</sc-if>',
        prose("{{afterText}}"),
    ]
    body = f"""
{transcript(items, bottom='{{transcriptBottom}}')}
{top_bar('Scout', status_dyn())}
{bottom_fade()}
{stage_strip()}
{composer(placeholder='Message Scout…', stop_default=False)}"""
    logic = f"""
  renderVals() {{
    const st = this.props.state || 'released';
    const d = (this.state && this.state.draft) || '';
    const line = (c, label, tail) => ({{ dotColor: c, dotHalo: 'none', statusColor: c, statusLabel: label, statusTail: tail }});
    const M = {{
      released: {{
        isReleased: true, isAgain: false, transcriptBottom: '140',
        afterText: 'Ask me anything else about them \\u2014 I don\\u2019t need a desktop for that.',
        hasDesk: false, thumbOpacity: '1', deskLabel: '', deskLine: '', deskColor: '{META}',
        watchLabel: 'Watch', watchColor: '{ACCENT_INK}',
        status: line('{IDLE}', 'Idle \\u00b7 8m', ' \\u00b7 no desktop')
      }},
      again: {{
        isReleased: false, isAgain: true, transcriptBottom: '186',
        afterText: 'Portal is open. Downloading the spec sheet now.',
        hasDesk: true, thumbOpacity: '1', deskLabel: 'Desktop 1',
        deskLine: 'Working \\u00b7 downloading the spec sheet', deskColor: '{LIVE}',
        watchLabel: 'Watch', watchColor: '{ACCENT_INK}',
        status: line('{LIVE}', 'Working \\u00b7 12s', ' \\u00b7 Desktop 1')
      }}
    }};
    const m = M[st];
    return Object.assign({{}}, m, m.status, {{
      draft: d, onType: (e) => this.setState({{ draft: e.target.value }}),
      showStop: false, showSend: true, send: () => this.setState({{ draft: '' }})
    }});
  }}"""
    props = dict(PV, state={"editor": "enum", "options": ["released", "again"], "default": "released"})
    return head("Cua · Giving a desktop back, and asking again") + phone(body) + script(props, logic)


BOARDS = {
    "cua-alloc.dc.html": (board_alloc, 0, 2528, 390, 844,
                          "Phone · opening a desktop: ask, reuse, start with stages, ready, switch"),
    "cua-wait.dc.html": (board_wait, 470, 2528, 390, 844,
                         "Phone · when it has to wait: the 4 GB floor, a failed start, a host offline"),
    "cua-watch.dc.html": (board_watch, 940, 2528, 390, 844,
                          "Phone · watching — the overlay names who is driving"),
    "cua-handoff.dc.html": (board_handoff, 1410, 2528, 390, 844,
                            "Phone · taking over: pausing, yours, lost, reconnecting, resumed"),
    "cua-stopped.dc.html": (board_stopped, 1880, 2528, 390, 844,
                            "Phone · giving a desktop back, and getting a different one later"),
}
