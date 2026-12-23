function createBridge({ onState, onRefreshError, syncActions }) {
  // Only settings can have multiple live requests. Match replies to both
  // operation and ID so retired requests cannot satisfy newer calls.
  const calls = new Map();
  let webview, sequence = 0;
  const pending = op => calls.get(op)?.size > 0;
  const retire = op => calls.get(op)?.clear();

  function request(op, requestId, fields) {
    const message = { op, requestId };
    switch (op) {
      case 'signIn': case 'cancel': case 'signOut': case 'refresh':
      case 'website': case 'topUp': case 'releases': case 'keys': case 'catalog':
        break;
      case 'agentGuide':
        message.agentId = fields.agentId;
        break;
      case 'report':
        message.from = fields.from;
        message.to = fields.to;
        message.keyId = fields.keyId;
        break;
      case 'models': case 'preview':
        message.keyId = fields.keyId;
        message.scope = fields.scope;
        message.gateway = fields.gateway;
        if (op === 'preview') {
          message.agentIds = fields.agentIds;
          message.models = fields.models;
        }
        break;
      case 'previewRestore':
        message.agentIds = fields.agentIds;
        break;
      case 'confirm':
        message.ticket = fields.ticket;
        break;
      case 'settings': {
        const { lang, theme, visible, topmost, scale, metric, models } = fields.settings;
        message.settings = { lang, theme, visible, topmost, scale, metric, models };
        break;
      }
      default:
        throw new Error('Unsupported operation');
    }
    return message;
  }

  function receive({ op, data, requestId, error }) {
    if (op === 'state') {
      onState(data);
      return;
    }
    if (op === 'refresh' && requestId == null && error) {
      onRefreshError(error);
      return;
    }
    const requests = calls.get(op);
    const done = requests?.get(requestId);
    if (!done) return;
    requests.delete(requestId);
    done(data, error);
    syncActions();
  }

  function send(op, fields, done) {
    const requestId = ++sequence;
    const message = request(op, requestId, fields);
    let requests = calls.get(op);
    if (!requests) {
      requests = new Map();
      calls.set(op, requests);
    } else if (op !== 'settings') requests.clear();
    requests.set(requestId, done);
    syncActions();
    try {
      webview.postMessage(JSON.stringify(message));
    } catch {
      receive({ op, requestId, error: 'unavailable' });
    }
  }

  function start(view) {
    if (!view) return false;
    try {
      if (!webview) {
        view.addEventListener('message', event => receive(event.data));
        webview = view;
      }
      webview.postMessage(JSON.stringify({ op: 'ready' }));
      return true;
    } catch {
      return false;
    }
  }

  return { start, send, pending, retire };
}
