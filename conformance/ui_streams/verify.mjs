import { readFile, readdir } from 'node:fs/promises';
import { join } from 'node:path';
import { enforceEvents, runHttpRequest, transformChunks, transformHttpEventStream, verifyEvents } from '@ag-ui/client';
import { MessageSchema } from '@ag-ui/core/schemas';
import { parseJsonEventStream, readUIMessageStream, uiMessageChunkSchema, validateUIMessages } from 'ai';
import { lastValueFrom, toArray } from 'rxjs';

const warn = console.warn;
console.warn = (...args) => {
  warn(...args);
  throw new Error(`AG-UI deviation: ${args.join(' ')}`);
};

const verifiers = {
  async ai_sdk({ stream, messages = [] }) {
    if (stream === undefined) return validateUIMessages({ messages });
    if (!stream.endsWith('data: [DONE]\n\n')) throw new Error('the stream does not end with data: [DONE]');

    let aborted = false;
    let content = false;
    const bytes = new Response(stream).body;
    const chunks = parseJsonEventStream({ stream: bytes, schema: uiMessageChunkSchema }).pipeThrough(
      new TransformStream({
        transform(result, controller) {
          if (!result.success) throw result.error;
          if (result.value.type === 'abort') aborted = true;
          if (!['start', 'finish'].includes(result.value.type)) content = true;
          if (result.value.type !== 'error') controller.enqueue(result.value);
        },
      }),
    );
    const continued = messages.at(-1)?.role === 'assistant' ? messages.at(-1) : undefined;
    const errors = [];
    let message;
    for await (message of readUIMessageStream({ stream: chunks, message: continued, onError: (e) => errors.push(e) }));
    if (errors.length) throw errors[0];
    if (!message && (aborted || !content)) return;
    if (!message) throw new Error('the stream made no message');
    return validateUIMessages({ messages: [...(continued ? messages.slice(0, -1) : messages), message] });
  },

  async ag_ui({ stream, messages = [] }) {
    if (stream === undefined) return messages.forEach((message) => MessageSchema.parse(message));

    const response = () => Promise.resolve(new Response(stream, { headers: { 'content-type': 'text/event-stream' } }));
    const events = await lastValueFrom(
      transformHttpEventStream(runHttpRequest(response)).pipe(enforceEvents(), transformChunks(), verifyEvents(), toArray()),
    );
    if (events[0]?.type !== 'RUN_STARTED') throw new Error('the run does not start with RUN_STARTED');
    if (!['RUN_FINISHED', 'RUN_ERROR'].includes(events.at(-1)?.type)) throw new Error('the run does not end');
  },
};

const directory = process.argv[2];
const files = (await readdir(directory)).filter((file) => file.endsWith('.json'));
if (files.length === 0) throw new Error(`no samples in ${directory}`);

let failures = 0;
for (const file of files) {
  const sample = JSON.parse(await readFile(join(directory, file), 'utf8'));
  try {
    await verifiers[sample.format](sample);
  } catch (error) {
    failures += 1;
    console.error(`${file} (${sample.format}): ${error.message}\n${sample.stream ?? JSON.stringify(sample.messages)}`);
  }
}
console.log(`Verified ${files.length - failures} of ${files.length} samples.`);
if (failures) process.exit(1);
