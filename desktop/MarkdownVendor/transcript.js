/* One DOM per conversation. Unchanged message nodes survive streaming updates. */
(() => {
  'use strict';
  const root = document.getElementById('transcript');
  const older = document.getElementById('older');
  const post = body => window.webkit?.messageHandlers.transcript.postMessage(body);
  const escape = value => String(value).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
  const parser = new marked.Marked({ gfm: true, breaks: false });
  parser.use({ renderer: { code({text, lang}) {
    const language = (lang || '').split(/\s/)[0];
    return `<pre><code${language ? ` class="language-${escape(language)}"` : ''}>${escape(text)}</code></pre>`;
  } } });
  const cache = new Map();
  let following = true, selectionPending = null, currentSession = null;
  const nearBottom = () => innerHeight + scrollY >= document.documentElement.scrollHeight - 80;
  const allowedURL = value => !/^\s*(?:javascript|data|vbscript|blob):/i.test(value);

  // Match iOS MediaAttachmentsView.fileCard: file-type icon, filename, chevron.
  // These are interface vectors, never attachment previews or image requests.
  function fileIcon(filename) {
    const ext = filename.split('.').pop().toLowerCase();
    let kind = 'other';
    if (['png', 'jpg', 'jpeg', 'gif', 'webp', 'heic', 'bmp', 'tiff'].includes(ext)) kind = 'image';
    else if (['mp4', 'mov', 'm4v', 'webm'].includes(ext)) kind = 'video';
    else if (ext === 'pdf') kind = 'pdf';
    else if (['md', 'markdown', 'txt'].includes(ext)) kind = 'markdown';
    const paths = {
      image: '<rect x="2.5" y="4.5" width="19" height="15" rx="2"/><circle cx="8" cy="9" r="1.5"/><path d="m3 17 5-5 4 4 3-3 6 5"/>',
      video: '<rect x="2.5" y="4.5" width="19" height="15" rx="2"/><path d="m10 8 6 4-6 4Z"/>',
      pdf: '<path d="M14 2.5H6a2 2 0 0 0-2 2v15a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-11Zm0 0v6h6M8 12h3v4H8Zm6 0h2m-2 4h2M8 19h8"/>',
      markdown: '<path d="M14 2.5H6a2 2 0 0 0-2 2v15a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-11Zm0 0v6h6M8 12h8m-8 4h8"/>',
      other: '<path d="M14 2.5H6a2 2 0 0 0-2 2v15a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-11Zm0 0v6h6"/>'
    };
    const icon = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    icon.classList.add('file-icon'); icon.dataset.kind = kind;
    icon.setAttribute('viewBox', '0 0 24 24'); icon.setAttribute('aria-hidden', 'true');
    icon.setAttribute('focusable', 'false'); icon.innerHTML = paths[kind];
    return icon;
  }

  function fileState(button, state) {
    button.dataset.state = state;
    button.disabled = state === 'opening';
    button.setAttribute('aria-busy', String(state === 'opening'));
    button.querySelector('.file-status').textContent = state === 'opening' ? 'Opening…' : state === 'failed' ? 'Retry' : '';
    button.setAttribute('aria-label', `${state === 'failed' ? 'Retry opening file' : 'Open file'}: ${button.dataset.label}`);
    button.title = state === 'failed' ? 'Couldn’t open this file. Click to try again.' : button.dataset.label;
  }

  function linkifyText(container) {
    const walker = document.createTreeWalker(container, NodeFilter.SHOW_TEXT);
    const nodes = [];
    while (walker.nextNode()) {
      if (!walker.currentNode.parentElement.closest('a, pre, code, button, script, style')) nodes.push(walker.currentNode);
    }
    // Absolute file paths in replies use the same native opener as Markdown links.
    const pattern = /https?:\/\/[^\s<>]+|(?:~\/|\/Users\/|\/tmp\/|\/Volumes\/)[^\s<>"']+/g;
    for (const node of nodes) {
      const text = node.textContent;
      // File handoffs occupy their own line and can contain spaces or balanced
      // punctuation. Recognize the whole line before matching inline paths.
      const standalone = [...text.matchAll(/^([ \t]*)((?:~\/|\/Users\/|\/tmp\/|\/Volumes\/)[^\n<>"']+)$/gm)].map(match => ({
        index: match.index + match[1].length, text: match[2].trimEnd()
      }));
      const inline = [...text.matchAll(pattern)].filter(match => !standalone.some(path =>
        match.index >= path.index && match.index < path.index + path.text.length
      )).map(match => ({index: match.index, text: match[0].replace(/[.,;!?)}\]]+$/, '')}));
      const matches = [...standalone, ...inline].sort((a, b) => a.index - b.index);
      if (!matches.length) continue;
      const fragment = document.createDocumentFragment();
      let cursor = 0;
      for (const match of matches) {
        fragment.append(document.createTextNode(text.slice(cursor, match.index)));
        const link = document.createElement('a');
        link.textContent = match.text;
        link.setAttribute('href', match.text);
        fragment.append(link);
        cursor = match.index + match.text.length;
      }
      fragment.append(document.createTextNode(text.slice(cursor)));
      node.replaceWith(fragment);
    }
  }

  function render(article, message) {
    article.className = message.role === 'user' ? 'user' : 'assistant';
    article.setAttribute('aria-label', message.role === 'user' ? 'Your message' : 'Assistant message');
    if (message.role === 'user') article.textContent = message.text;
    else {
      const fragment = DOMPurify.sanitize(parser.parse(message.text), {
        USE_PROFILES: { html: true },
        FORBID_TAGS: ['style', 'script', 'iframe', 'object', 'embed', 'form', 'button', 'textarea', 'select'],
        FORBID_ATTR: ['style', 'srcset', 'id', 'name', 'autofocus', 'contenteditable'],
        ALLOW_DATA_ATTR: false,
        RETURN_DOM_FRAGMENT: true,
        ALLOWED_URI_REGEXP: /^(?:(?:https?|mailto|file):|[^a-z]|[a-z+.\-]+(?:[^a-z+.\-:]|$))/i
      });
      const files = [...fragment.querySelectorAll('img')].map(image => {
        const link = image.closest('a');
        return {image, link, href: link?.getAttribute('href') || image.getAttribute('src') || ''};
      });
      for (const {image, link, href} of files) {
        let filename = href.split(/[?#]/)[0].split('/').pop() || image.alt || 'file';
        try { filename = decodeURIComponent(filename); } catch { /* Keep the original filename. */ }
        const button = document.createElement('button');
        button.type = 'button'; button.className = 'file-button';
        button.dataset.fileId = crypto.randomUUID(); button.dataset.href = href;
        button.dataset.label = filename;
        const name = document.createElement('span'); name.className = 'file-name'; name.textContent = filename;
        const status = document.createElement('span'); status.className = 'file-status'; status.setAttribute('aria-live', 'polite');
        const chevron = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        chevron.classList.add('file-chevron'); chevron.setAttribute('viewBox', '0 0 12 16');
        chevron.setAttribute('aria-hidden', 'true'); chevron.setAttribute('focusable', 'false');
        chevron.innerHTML = '<path d="m4 3 5 5-5 5"/>';
        button.append(fileIcon(filename), name, status, chevron);
        button.setAttribute('aria-label', `Open file: ${filename}`);
        button.title = image.alt || filename;
        if (!href || !allowedURL(href)) { button.disabled = true; status.textContent = 'Unavailable'; }
        image.replaceWith(button);
        // Keep captions, while avoiding a button nested inside a link. Capture
        // every target first so multiple images in one link all open that file.
        if (link?.parentNode) link.replaceWith(...link.childNodes);
      }
      article.replaceChildren(fragment);
      for (const input of article.querySelectorAll('input')) {
        if (input.type !== 'checkbox') input.remove();
        else input.disabled = true;
      }
      for (const pre of article.querySelectorAll('pre')) {
        const code = pre.querySelector('code');
        if (!code) continue;
        const block = document.createElement('div');
        block.className = 'code-block';
        const toolbar = document.createElement('div');
        toolbar.className = 'code-toolbar';
        const language = code.className.match(/language-([^\s]+)/)?.[1] || '';
        const label = document.createElement('span');
        label.textContent = language || 'Code';
        const copy = document.createElement('button');
        copy.type = 'button'; copy.textContent = 'Copy';
        copy.setAttribute('aria-label', 'Copy code');
        copy.addEventListener('click', () => post({ type: 'copy', text: code.textContent }));
        toolbar.append(label, copy);
        pre.replaceWith(block); block.append(toolbar, pre);
        if (language && hljs.getLanguage(language)) hljs.highlightElement(code);
      }
      for (const table of article.querySelectorAll('table')) {
        const scroller = document.createElement('div'); scroller.className = 'table-scroll';
        scroller.tabIndex = 0; scroller.setAttribute('role', 'region'); scroller.setAttribute('aria-label', 'Table');
        table.replaceWith(scroller); scroller.append(table);
      }
      for (const heading of article.querySelectorAll('h1,h2,h3,h4,h5,h6')) {
        heading.id = heading.textContent.toLowerCase().replace(/[^\p{L}\p{N}\s-]/gu, '').trim().replace(/\s+/g, '-');
      }
    }
    linkifyText(article);
    for (const link of article.querySelectorAll('a')) {
      const href = link.getAttribute('href') || '';
      if (!allowedURL(href)) link.removeAttribute('href');
      link.title = href;
      link.rel = 'noopener noreferrer';
    }
  }

  document.addEventListener('click', event => {
    const file = event.target.closest('button.file-button');
    if (file) {
      event.preventDefault(); event.stopPropagation();
      if (file.disabled) return;
      fileState(file, 'opening');
      post({type: 'openFile', id: file.dataset.fileId, href: file.dataset.href, command: event.metaKey});
      return;
    }
    const link = event.target.closest('a[href]');
    if (!link) return;
    event.preventDefault();
    const href = link.getAttribute('href');
    if (href.startsWith('#')) {
      let id; try { id = decodeURIComponent(href.slice(1)); } catch { return; }
      const target = link.closest('article')?.querySelector(`[id="${CSS.escape(id)}"]`);
      target?.scrollIntoView({block: 'start'});
    } else post({ type: 'open', href, command: event.metaKey });
  });
  older.addEventListener('click', () => { if (!older.disabled) post({type: 'older'}); });
  addEventListener('scroll', () => {
    following = nearBottom(); post({type: 'scroll', following});
  }, {passive: true});
  new ResizeObserver(() => { if (following) scrollTo(0, document.documentElement.scrollHeight); }).observe(root);
  addEventListener('resize', () => { if (following) scrollTo(0, document.documentElement.scrollHeight); });

  window.lfgTranscript = {
    fileResult({id, failed}) {
      const button = root.querySelector(`[data-file-id="${CSS.escape(id)}"]`);
      if (!button) return;
      fileState(button, failed ? 'failed' : 'ready');
    },
    update(payload) {
      const reset = currentSession !== payload.sessionID;
      if (reset) { cache.clear(); root.replaceChildren(); selectionPending = null; currentSession = payload.sessionID; }
      following = reset || payload.following;
      const anchor = [...root.children].find(node => node.getBoundingClientRect().bottom > 0);
      const anchorY = anchor?.getBoundingClientRect().top;
      const oldY = scrollY;
      document.body.style.setProperty('--top-inset', `${Math.max(0, payload.topInset) + 16}px`);
      older.hidden = !payload.hasMore;
      older.disabled = payload.loadingOlder;
      older.textContent = payload.loadingOlder ? 'Loading…' : 'Earlier messages';
      const ids = new Set(payload.messages.map(m => m.id));
      for (const [id, entry] of cache) if (!ids.has(id)) { entry.node.remove(); cache.delete(id); }
      let previous = null;
      for (const message of payload.messages) {
        let entry = cache.get(message.id);
        if (!entry) {
          entry = {node: document.createElement('article'), text: null, role: null};
          entry.node.dataset.messageId = message.id;
          cache.set(message.id, entry);
        }
        const expected = previous ? previous.nextSibling : root.firstChild;
        if (expected !== entry.node) root.insertBefore(entry.node, expected);
        // Defer mutation of a selected reply until selection clears. Streaming
        // must not tear the text out from under a reader who is copying it.
        const selection = getSelection();
        const selected = !selection.isCollapsed && selection.containsNode(entry.node, true);
        if (entry.text !== message.text || entry.role !== message.role) {
          if (selected) selectionPending = payload;
          else { render(entry.node, message); entry.text = message.text; entry.role = message.role; }
        }
        previous = entry.node;
      }
      if (following) scrollTo(0, document.documentElement.scrollHeight);
      else if (anchor?.isConnected) scrollBy(0, anchor.getBoundingClientRect().top - anchorY);
      else scrollTo(0, oldY);
    },
    copied() {
      // Keep confirmation accessible without changing the code or selection.
      const button = document.activeElement;
      if (button?.getAttribute('aria-label') === 'Copy code') {
        button.textContent = 'Copied'; setTimeout(() => { button.textContent = 'Copy'; }, 1500);
      }
    }
  };
  document.addEventListener('selectionchange', () => {
    if (getSelection().isCollapsed && selectionPending) {
      const pending = selectionPending; selectionPending = null; window.lfgTranscript.update(pending);
    }
  });
  post({type: 'ready'});
})();
