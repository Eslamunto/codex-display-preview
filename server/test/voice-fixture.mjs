// Opt-in real Codex turns in an empty, disposable project. The simulator
// receives only this thread's ID and the expected synthetic answer.
import { randomUUID } from 'node:crypto';
import { realpathSync } from 'node:fs';
import { setTimeout as wait } from 'node:timers/promises';
import { Session, readHistory } from '../src/codex.ts';

export function voiceFixture(project) {
  const root = realpathSync(project);
  const label = 'Plum' + randomUUID().slice(0, 6);
  let thread;
  return {
    async seed() {
      const session = new Session();
      try {
        await session.ready;
        const models = (await session.call('model/list', {})).data;
        const model = (models.find(m => m.isDefault) ?? models[0]).model;
        // The saved conversation starts with desktop-style approval settings.
        // The actual reply has to switch back to the read-only voice profile.
        const result = await session.call('thread/start', {
          model, cwd:root, sandbox:'workspace-write', approvalPolicy:'on-request',
          environments:[], ephemeral:false, developerInstructions:'Reply with one word only. No tools.'
        });
        if (result.thread.cwd !== root || result.thread.ephemeral) throw Error('Unexpected voice project.');
        thread = session.threadId = result.thread.id;
        const text = 'Remember the test label ' + label + '. Answer READY only.';
        const answer = await session.sendInput({root}, [{type:'text', text, text_elements:[]}], () => {});
        if (!answer.includes('READY')) throw Error('Unexpected seed answer.');
      } finally { session.close(); }
      await wait(800);
      return {thread, label};
    },
    async verify() {
      const {data} = await readHistory('thread/turns/list', {
        threadId:thread, limit:3, sortDirection:'desc', itemsView:'full'
      });
      const inputs = data[0]?.items.filter(i => i.type === 'userMessage');
      if (data.length !== 2 || data.some(t => t.status !== 'completed') ||
          inputs.length !== 1 || inputs[0].content[0]?.text !== 'Repeat the label only.' ||
          !data[0].items.some(i => i.type === 'agentMessage' && i.text?.includes(label))) {
        throw Error('Expected one persisted voice reply with the original context.');
      }
    },
    async archive() {
      if (!thread) return;
      const session = new Session();
      try {
        await session.ready;
        await session.call('thread/archive', {threadId:thread});
        thread = undefined;
      } finally { session.close(); }
    }
  };
}
