import Foundation

enum PrompterWebPage {
    static func html(session: UUID) -> String {
        #"""
        <!doctype html>
        <html lang="en">
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <title>Prompter</title>
        <style>
          :root { color-scheme: dark; --accent:#87ceff }
          * { box-sizing:border-box }
          body { margin:0; background:black; color:white; font-family:system-ui,sans-serif; overflow:hidden }
          main { position:fixed; inset:max(10px,env(safe-area-inset-top)) max(4vw,env(safe-area-inset-right))
                 max(10px,env(safe-area-inset-bottom)) max(4vw,env(safe-area-inset-left));
                 -webkit-text-size-adjust:100%; overflow:hidden }
          main.mirror { transform:scaleX(-1) }
          #text { position:absolute; width:100%; padding:0 3%; overflow-wrap:anywhere;
                  font-size:var(--size); line-height:1.34; font-weight:600; color:#c2c8d0 }
          #text span.past { color:#858e9a }
          #text span.current { color:white }
          #guide { position:absolute; top:40%; height:.4em; width:.4em; background:var(--accent);
                   transform:translateY(-50%); border-radius:50% }
          #state { position:absolute; inset:0 0 auto; padding:5px; text-align:center;
                   font-size:clamp(13px,3vh,18px); color:var(--accent); background:black }
          #notice { position:fixed; inset:0; place-content:center; text-align:center; font-size:22px }
          #notice:not([hidden]) { display:grid }
          #card { height:100%; text-align:center; overflow-wrap:anywhere; align-content:safe center; overflow-y:auto;
                  padding:28px 2% 8px; font-size:var(--size); line-height:1.28; font-weight:600 }
          #next { color:var(--accent); display:block; font-size:.67em; margin-top:.8em }
          #next:empty { display:none }
          @media (prefers-reduced-motion:no-preference) { #text.moving { transition:transform .15s ease-out } }
        </style>
        <div id="notice">Connecting…</div>
        <main hidden>
          <div id="guide"></div>
          <div id="text"></div>
          <div id="card"><div id="cue"></div><div id="next"></div></div>
          <div id="state"></div>
        </main>
        <script>
        'use strict';
        const byID = id => document.getElementById(id);
        const main = document.querySelector('main'), text = byID('text'), card = byID('card');
        const guide = byID('guide'), state = byID('state'), notice = byID('notice');
        let frame, stream, retry, lastSeen = Date.now(), ended = false, hadDisplay = false;
        function clear(message) {
          frame = null;
          text.replaceChildren();
          byID('cue').textContent = byID('next').textContent = state.textContent = '';
          main.hidden = true;
          notice.textContent = message;
          notice.hidden = false;
        }
        function align(animate = false) {
          if (!frame) return;
          main.style.setProperty('--size', frame.size + 'px');
          if (frame.kind !== 'script') {
            // Keep a complete cue and its handoff together on small screens.
            card.style.fontSize = '';
            let size = frame.size;
            while (size > 14 && card.scrollHeight > card.clientHeight) {
              size -= 2;
              card.style.fontSize = size + 'px';
            }
            return;
          }
          const words = text.children;
          const i = Math.min(words.length - 1, Math.max(0, frame.index));
          if (!words[i]) return;
          text.classList.toggle('moving', animate && !document.hidden);
          const y = words[i].offsetTop;
          const lineHeight = parseFloat(getComputedStyle(text).lineHeight);
          text.style.transform = 'translateY(' + (main.clientHeight * .4 - y - lineHeight / 2) + 'px)';
          const tops = Array.from(words, span => span.offsetTop);
          tops.forEach((top, j) => {
            const style = top === y ? 'current' : top < y ? 'past' : '';
            if (words[j].className !== style) words[j].className = style;
          });
        }
        function render(value) {
          const changed = !frame || frame.id !== value.id || frame.kind !== value.kind;
          const animate = !changed && value.size === frame.size && Math.abs(value.index - frame.index) < 12;
          frame = value;
          main.hidden = false;
          notice.hidden = true;
          main.classList.toggle('mirror', frame.mirrored);
          const reading = frame.kind === 'script';
          text.hidden = guide.hidden = !reading;
          card.hidden = reading;
          state.textContent = frame.kind === 'pause' || frame.kind === 'end' ? '' :
            frame.paused ? 'Paused' : frame.kind === 'cue' ? 'Cue' : '';
          state.hidden = !state.textContent;
          if (changed) {
            text.replaceChildren();
            byID('cue').textContent = byID('next').textContent = '';
            card.scrollTop = 0;
            if (reading) {
              const fragment = document.createDocumentFragment();
              for (const word of frame.words) {
                const span = document.createElement('span');
                span.textContent = word;
                fragment.append(span, ' ');
              }
              text.append(fragment);
            } else {
              byID('cue').textContent = frame.kind === 'end' ? 'End' :
                frame.kind === 'pause' ? 'Paused' : frame.words.join(' ');
              byID('next').textContent = frame.next;
            }
          }
          align(animate);
        }
        function finish(message) {
          ended = true;
          clearTimeout(retry);
          stream.close();
          clear(message);
        }
        function reconnect() {
          // A refused connection can leave EventSource permanently closed.
          stream.close();
          clearTimeout(retry);
          retry = setTimeout(connect, 900);
        }
        function connect() {
          if (ended) return;
          clearTimeout(retry);
          if (stream) stream.close();
          stream = new EventSource('/events/\#(session.uuidString)');
          stream.onerror = reconnect;
          stream.onmessage = event => {
            lastSeen = Date.now();
            hadDisplay = true;
            render(JSON.parse(event.data));
          };
          stream.addEventListener('ping', () => { lastSeen = Date.now(); });
          stream.addEventListener('ended', () => finish('Prompter ended'));
          stream.addEventListener('busy', () => {
            if (!hadDisplay) finish('Display in use');
            else reconnect();
          });
        }
        window.addEventListener('resize', () => align());
        window.addEventListener('pagehide', () => { clearTimeout(retry); stream.close(); clear('Disconnected'); });
        window.addEventListener('pageshow', event => { if (event.persisted) connect(); });
        function check() {
          if (ended || Date.now() - lastSeen < 6000) return;
          clear('Disconnected. Reconnecting…');
          lastSeen = Date.now();
          connect();
        }
        document.addEventListener('visibilitychange', check);
        setInterval(check, 500);
        connect();
        </script>
        </html>
        """#
    }
}
