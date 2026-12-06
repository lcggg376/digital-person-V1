const bridgePath = '/admin/conversation_bridge.dart.js';

export function browserConversations() {
  let opening;
  let attempt = 0;

  function open() {
    if (window.xiaoqiAdminConversations) return Promise.resolve(window.xiaoqiAdminConversations);
    if (opening) return opening;

    opening = new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.type = 'module';
      script.src = attempt === 0 ? bridgePath : `${bridgePath}?retry=${attempt}`;
      attempt += 1;
      const fail = () => {
        script.remove();
        reject(Object.assign(new Error('浏览器会话读取组件尚未就绪，请重试'), { code: 'CONVERSATION_BRIDGE_UNAVAILABLE' }));
      };
      script.addEventListener('error', fail, { once: true });
      script.addEventListener('load', () => {
        if (window.xiaoqiAdminConversations) resolve(window.xiaoqiAdminConversations);
        else fail();
      }, { once: true });
      document.head.append(script);
    }).finally(() => { opening = undefined; });
    return opening;
  }

  return {
    async listConversations(params) { return (await open()).listConversations(params); },
    async readConversation(id) { return (await open()).readConversation(id); },
    async listTurns(params) { return (await open()).listTurns(params); },
    async readTurn(id) { return (await open()).readTurn(id); },
    async countTurns(since, until) { return (await open()).countTurns(since, until); },
  };
}
