<div>
<section id="demo" class="home-section home-demo-section">
  <div class="home-section-inner">
    <div>
<link rel="stylesheet" href="assets/css/home-tour.css">
<div class="home-demo-frame home-tour-frame" data-demo-video>
  <img class="home-tour-cover home-tour-cover--light" src="assets/images/home/tour-cover.jpg" width="1600" height="900" loading="lazy" alt="You don't need Python or JavaScript for AI. Use Ruby.">
  <img class="home-tour-cover home-tour-cover--dark" src="assets/images/home/tour-cover-dark.jpg" width="1600" height="900" loading="lazy" alt="You don't need Python or JavaScript for AI. Use Ruby.">
  <video class="home-demo-video" src="https://github.com/crmne/ruby_llm/releases/download/v2.1.0/rubyllm-tour.mp4" preload="none" playsinline></video>
  <button class="home-play-button" type="button" aria-label="Play the RubyLLM tour">
    <span aria-hidden="true"></span>
  </button>
</div>
</div>
  </div>
</section>

<section class="home-section home-band home-models-section">
  <div class="home-section-inner">
    <h2 class="home-heading"><%= site.provider_count %> providers. One API.</h2>
    <p class="home-lead">
      Build with the models you want. Move between hosted and local providers without rewriting your application, or connect an OpenAI-compatible endpoint.
    </p>

    <div class="home-code-grid home-model-switcher" data-model-switcher
         data-anthropic-opus="<%= h site.models.anthropic_opus %>"
         data-cohere-chat="<%= h site.models.cohere_chat %>"
         data-deepseek-chat="<%= h site.models.deepseek_chat %>"
         data-gemini-current="<%= h site.models.gemini_current %>"
         data-gpustack-chat="<%= h site.models.gpustack_chat %>"
         data-mistral-chat="<%= h site.models.mistral_chat %>"
         data-ollama-chat="<%= h site.models.ollama_chat %>"
         data-openai-current="<%= h site.models.openai_current %>"
         data-perplexity-chat="<%= h site.models.perplexity_chat %>"
         data-xai-chat="<%= h site.models.xai_chat %>"
         aria-label="Same RubyLLM API across providers">

<pre class="ruby home-code-card home-model-switcher-code" data-title="Anthropic" data-model-switcher-code="true">chat = RubyLLM.chat(model: &quot;<%= site.models.anthropic_opus %>&quot;)
chat.ask &quot;Hello!&quot;</pre>

    </div>

    <div class="provider-icons" aria-label="Supported AI providers">
      <a href="https://anthropic.com" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/anthropic-text.svg" width="182" height="24" loading="lazy" alt="Anthropic" class="logo-wide"></a>
      <a href="https://azure.microsoft.com/products/ai-services/openai-service" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/azureai-color.svg" width="24" height="24" loading="lazy" alt="Azure AI" class="logo-mark"><img src="assets/images/providers/azureai-text.svg" width="96" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://aws.amazon.com/bedrock/" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/bedrock-color.svg" width="24" height="24" loading="lazy" alt="Amazon Bedrock" class="logo-mark"><img src="assets/images/providers/bedrock-text.svg" width="214" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://cohere.com" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/cohere-color.svg" width="24" height="24" loading="lazy" alt="Cohere" class="logo-mark"><img src="assets/images/providers/cohere-text.svg" width="102" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://deepgram.com" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/deepgram-text.svg" width="146" height="32" loading="lazy" alt="Deepgram" class="logo-wide"></a>
      <a href="https://deepseek.com" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/deepseek-color.svg" width="24" height="24" loading="lazy" alt="DeepSeek" class="logo-mark"><img src="assets/images/providers/deepseek-text.svg" width="131" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://elevenlabs.io" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/elevenlabs-text.svg" width="175" height="24" loading="lazy" alt="ElevenLabs" class="logo-wide"></a>
      <a href="https://ai.google.dev" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/gemini-color.svg" width="24" height="24" loading="lazy" alt="Gemini" class="logo-mark"><img src="assets/images/providers/gemini-text.svg" width="98" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://gpustack.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/gpustack-logo.png" width="1800" height="300" loading="lazy" alt="GPUStack" class="logo-wide"></a>
      <a href="https://www.hetzner.com/" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/hetzner-color.svg" width="24" height="24" loading="lazy" alt="" class="logo-mark"><span class="logo-wordmark">Hetzner</span></a>
      <a href="https://dev.meta.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/meta-color.svg" width="24" height="24" loading="lazy" alt="Meta" class="logo-mark"><img src="assets/images/providers/meta-text.svg" width="75" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://www.minimax.io" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/minimax-color.svg" width="24" height="24" loading="lazy" alt="MiniMax" class="logo-mark"><img src="assets/images/providers/minimax-text.svg" width="114" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://mistral.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/mistral-color.svg" width="24" height="24" loading="lazy" alt="Mistral AI" class="logo-mark"><img src="assets/images/providers/mistral-text.svg" width="134" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://www.moonshot.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/moonshot.svg" width="24" height="24" loading="lazy" alt="Moonshot AI" class="logo-mark logo-mono"><img src="assets/images/providers/moonshot-text.svg" width="171" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://ollama.com" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/ollama.svg" width="24" height="24" loading="lazy" alt="" class="logo-mark logo-mono"><span class="logo-wordmark">Ollama</span></a>
      <a href="https://ollama.com/cloud" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/ollama.svg" width="24" height="24" loading="lazy" alt="" class="logo-mark logo-mono"><span class="logo-wordmark">Ollama Cloud</span></a>
      <a href="https://openai.com" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/openai.svg" width="24" height="24" loading="lazy" alt="OpenAI" class="logo-mark logo-mono"><img src="assets/images/providers/openai-text.svg" width="86" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://openrouter.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/openrouter.svg" width="24" height="24" loading="lazy" alt="OpenRouter" class="logo-mark logo-mono"><img src="assets/images/providers/openrouter-text.svg" width="143" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://perplexity.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/perplexity-color.svg" width="24" height="24" loading="lazy" alt="Perplexity" class="logo-mark"><img src="assets/images/providers/perplexity-text.svg" width="117" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://www.qwencloud.com" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/qwen-color.svg" width="24" height="24" loading="lazy" alt="" class="logo-mark"><span class="logo-wordmark">QwenCloud</span></a>
      <a href="https://typesafe.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/typesafe.svg" width="16" height="24" loading="lazy" alt="" class="logo-mark logo-mono"><span class="logo-wordmark">TypeSafe AI</span></a>
      <a href="https://cloud.google.com/vertex-ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/vertexai-color.svg" width="24" height="24" loading="lazy" alt="Vertex AI" class="logo-mark"><img src="assets/images/providers/vertexai-text.svg" width="119" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://x.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/xai.svg" width="24" height="24" loading="lazy" alt="xAI" class="logo-mark logo-mono"><img src="assets/images/providers/xai-text.svg" width="41" height="24" loading="lazy" alt="" class="logo-text"></a>
      <a href="https://z.ai" target="_blank" rel="noreferrer" class="provider-logo"><img src="assets/images/providers/zai.svg" width="24" height="24" loading="lazy" alt="Z.ai" class="logo-mark logo-mono"><img src="assets/images/providers/zai-text.svg" width="50" height="24" loading="lazy" alt="" class="logo-text"></a>
    </div>

    <p class="home-small-note home-models-note">
      <%= data.provider_coverage.summary.feature_count %> shared features, from chat and tools to media, files, and batches, checked against each provider's own documentation.
    </p>
    <p class="home-small-note home-models-links">
      <a href="docs/reference/provider-coverage_md.html">See what each provider supports</a>
      &middot;
      <a href="docs/reference/available-models_md.html">Browse models and pricing</a>
      &middot;
      <a href="docs/core-features/cost-and-usage-tracking_md.html">Track usage and costs</a>
    </p>

    <div class="home-provider-gem home-step">
      <div>
        <h3 class="home-step-title">Missing a provider?</h3>
        <p class="home-step-desc">Scaffold a provider gem with the same infrastructure as RubyLLM: configuration, tests, release setup, and a model registry that plugs into RubyLLM at runtime. Reuse a supported protocol without writing protocol code.</p>
        <a class="home-step-link" href="docs/reference/custom-providers_md.html#generate-a-new-provider">Provider gem guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="sh home-code-card">gem install ruby_llm --pre
ruby_llm provider-gem Acme \
  --api-base https://api.acme.example/v1</pre>

</div>
    </div>
  </div>
</section>

<section id="complete" class="home-section home-complete-section">
  <div class="home-section-inner">
    <h2 class="home-heading">A complete AI framework for Ruby</h2>
    <p class="home-lead">
      Build agents, run code safely, evaluate results, and track usage with shared Ruby and Rails conventions.
    </p>
  </div>

  <h3 class="home-group-title">Let agents do real work, safely</h3>
  <div class="home-steps home-steps--features">
    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Run code on your own servers</h3>
        <p class="home-step-desc">The model writes Ruby, Python, JavaScript, or shell to calculate and make files. Each run happens in a sandbox on your servers that cannot read your application or its secrets. The files it makes come back as attachments.</p>
        <a class="home-step-link" href="docs/advanced/code-execution_md.html">Code execution guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">chat = RubyLLM.chat
  .with_code_execution(python: %w[matplotlib])
chat.ask &quot;Chart revenue by month&quot;, with: &quot;revenue.csv&quot;

chat.messages.find(&amp;:tool_result?).attachments</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Ask before reaching further</h3>
        <p class="home-step-desc">Describe wider sandboxes as Ruby classes and list the ones the model may ask for. A call that needs one waits for a person to approve it, runs once, and never turns into standing access.</p>
        <a class="home-step-link" href="docs/advanced/sandboxes_md.html#asking-for-a-wider-sandbox">Sandboxes guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">class WorkspaceSandbox &lt; MXC::Sandbox
  writable Rails.root.join(&quot;storage/workspace&quot;)
end

chat = RubyLLM.chat
  .with_code_execution(escalate_to: [WorkspaceSandbox])
chat.ask &quot;Add a changelog entry for the export&quot;

chat.pending_questions.first.approve</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Teach them your workflows</h3>
        <p class="home-step-desc">Write skills in the open Agent Skills format: instructions, scripts, and reference files in a folder. The model loads a skill only when a task needs it and runs its scripts in the sandbox.</p>
        <a class="home-step-link" href="docs/tools/skills_md.html">Skills guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="text home-code-card">app/skills/invoices/
├── SKILL.md
├── references/TAX_RULES.md
└── scripts/build_invoice.py</pre>

<pre class="ruby home-code-card">chat = RubyLLM.chat
  .with_skills(:invoices)
  .with_code_execution(python: %w[reportlab])
chat.ask &quot;Bill order 1042 to ACME&quot;, with: &quot;order.json&quot;</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Connect them to your systems</h3>
        <p class="home-step-desc">Describe each MCP server as a Ruby class in <code>app/mcp</code>. Inputs pass in the current user, <code>only</code> picks the tools the model sees, and OAuth credentials are stored encrypted in your database.</p>
        <a class="home-step-link" href="docs/tools/mcp_md.html">MCP client guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">class Linear &lt; RubyLLM::MCP
  url &quot;https://mcp.linear.app/mcp&quot;
  inputs :user
  oauth owner: :user
  only :list_issues, :get_issue
end

chat.with_mcp(Linear.new(user: current_user))
    .ask &quot;What&#39;s blocking the release?&quot;</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Resume across jobs and deploys</h3>
        <p class="home-step-desc">A saved conversation is the agent's whole state. Any job can pick it up and continue, after a crash, a deploy, or a wait for approval.</p>
        <a class="home-step-link" href="docs/advanced/durable-agents-overview_md.html">Durable agents guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">class AgentJob &lt; ApplicationJob
  def perform(chat_id)
    SupportAgent.find(chat_id).complete
  end
end

chat = SupportAgent.find(chat_id)
chat.pending_questions.first.approve
AgentJob.perform_later(chat.id)</pre>

</div>
    </div>

    <div id="evaluations" class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Know they work</h3>
        <p class="home-step-desc">Keep questions and expected answers in a dataset next to an evaluation class in <code>app/evals</code>. RubyLLM checks each answer for correctness. Run the same evaluation from RSpec, Minitest, or Rake, and fail CI when a case fails.</p>
        <a class="home-step-link" href="docs/advanced/evaluations_md.html">Evaluations guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card rb" data-title="app/evals/support_evaluation.rb">class SupportEvaluation &lt; RubyLLM::Evaluation
  def perform(input)
    SupportAgent.new.ask(input)
  end
end</pre>

<pre class="yaml home-code-card yml" data-title="app/evals/support_evaluation.yml">cases:
  - name: within_return_window
    inputs: Can I return an unopened item after 14 days?
    expected_output: Yes, within 30 days if it is unopened.</pre>

<pre class="sh home-code-card">bin/rails &quot;ruby_llm:eval[SupportEvaluation]&quot;</pre>

</div>
    </div>
  </div>

  <h3 class="home-group-title">Run them in production</h3>
  <div class="home-code-grid home-code-grid--columns">

<pre class="ruby home-code-card md" data-title="Require human approval" data-href="tool-execution/#requiring-approval" data-doc-title="Requiring Approval">class IssueRefund &lt; RubyLLM::Tool
  description &quot;Issues a refund for an order&quot;
  requires_approval

  def execute(order_id:) = Refunds.issue!(order_id)
end</pre>

<pre class="ruby home-code-card md" data-title="Fall back to another model" data-href="error-handling/#model-fallbacks" data-doc-title="Model Fallbacks">RubyLLM.chat(model: &quot;<%= site.models.openai_current %>&quot;)
  .with_fallbacks(&quot;<%= site.models.anthropic_current %>&quot;)
  .ask &quot;Explain Ruby blocks&quot;</pre>

<pre class="ruby home-code-card md" data-title="Cache repeated prompts" data-href="prompt-caching/" data-doc-title="Prompt Caching">chat = RubyLLM.chat(model: &quot;<%= site.models.anthropic_current %>&quot;)
  .with_caching
chat.with_instructions(File.read(&quot;review.md&quot;), cache_until_here: true)
chat.ask &quot;Review this diff&quot;, with: &quot;changes.patch&quot;</pre>

<pre class="ruby home-code-card md" data-title="Usage and costs by customer" data-href="cost-and-usage-tracking/#one-shot-operations" data-doc-title="Cost and Usage Tracking">SupportAgent.new.with_owner(current_account).ask &quot;Where is order 42?&quot;

current_account.ruby_llm_usages.sum(:total_cost)</pre>

<pre class="ruby home-code-card md" data-title="Trace every run" data-href="opentelemetry/" data-doc-title="OpenTelemetry">OpenTelemetry::SDK.configure
RubyLLM::OpenTelemetry.enable

SupportAgent.new.ask &quot;Where is order 42?&quot;
# chat → execute_tool lookup_order → chat</pre>

<pre class="ruby home-code-card md" data-title="Coordinate agents in workflows" data-href="agentic-workflows/" data-doc-title="Agentic Workflows">RubyLLM.workflow(&quot;Write article&quot;) do |workflow|
  notes = workflow.step(&quot;Research&quot;) do
    ResearchAgent.new.ask(topic).content
  end
  workflow.step(&quot;Draft&quot;) do
    WriterAgent.new.ask(notes).content
  end
end</pre>

  </div>

  <h3 class="home-group-title">Work with your data</h3>
  <div class="home-code-grid home-code-grid--columns">

<pre class="ruby home-code-card md" data-title="Embed and rank your documents" data-href="rag/" data-doc-title="RAG">documents = [&quot;Ruby is expressive&quot;, &quot;Go is fast&quot;]
embeddings = RubyLLM.embed(documents)
ranked = RubyLLM.rerank(&quot;Ruby language&quot;, documents,
                        model: &quot;<%= site.models.rerank_cohere %>&quot;)</pre>

<pre class="ruby home-code-card md" data-title="Search the web with citations" data-href="provider-tools/" data-doc-title="Provider Tools">response = RubyLLM.chat
  .with_provider_tools(:web_search)
  .ask &quot;What&#39;s the latest Ruby release?&quot;

response.citations</pre>

<pre class="ruby home-code-card md" data-title="Ask for probabilities, choices, and scores" data-href="judgments/" data-doc-title="Judgments">class Urgency &lt; RubyLLM::Judge
  model &quot;jev-latest&quot;
  probability :urgent, &quot;Needs action today?&quot;
end

judgment = Urgency.judge(&quot;My account is locked!&quot;)
judgment.urgent.probability</pre>

<pre class="ruby home-code-card md" data-title="Cut costs with batches" data-href="batches/" data-doc-title="Batches">chats = documents.map do |doc|
  RubyLLM.chat(model: &quot;<%= site.models.anthropic_current %>&quot;)
    .with_instructions(&quot;Summarize in one line.&quot;)
    .ask_later(doc.text)
end

batch = RubyLLM.batch(chats)</pre>

  </div>

  <h3 class="home-group-title">Read, hear, and make media</h3>
  <div class="home-code-grid home-code-grid--columns">

<pre class="ruby home-code-card md" data-title="Turn documents into Markdown" data-href="ocr/" data-doc-title="Document OCR">document = RubyLLM.ocr &quot;scanned-contract.pdf&quot;
puts document.markdown</pre>

<pre class="ruby home-code-card md" data-title="Transcribe audio and generate speech" data-href="text-to-speech/" data-doc-title="Text to speech">transcript = RubyLLM.transcribe &quot;meeting.wav&quot;
RubyLLM.speak(transcript.text).save &quot;transcript.mp3&quot;</pre>

<pre class="ruby home-code-card md" data-title="Generate images and video" data-href="video-generation/" data-doc-title="Video generation">RubyLLM.paint &quot;a watercolor sunset over mountains&quot;
RubyLLM.animate &quot;a paper boat in a rainy gutter&quot;</pre>

<pre class="ruby home-code-card md" data-title="Moderate user content" data-href="moderation/" data-doc-title="Moderation">RubyLLM.moderate(comment.body).flagged?</pre>

  </div>

  <div class="home-code-cta">
    <p>Give agents <a href="docs/advanced/memory_md.html">memory</a>.
      Use <a href="docs/reference/configuration-connection_md.html#contexts-isolated-configurations">separate configurations for each tenant</a>
      and <a href="docs/advanced/error-handling_md.html#automatic-retries">retries</a> when requests fail,
      or explore community gems for <a href="docs/reference/ecosystem_md.html#rubyllmmonitoring">monitoring dashboards</a>.
    </p>
  </div>
</section>

<section id="rails-integration" class="home-section home-band home-rails-section">
  <div class="home-section-inner">
    <h2 class="home-heading">Feels at home in Rails</h2>
    <p class="home-lead">
      Save conversations with Active Record and stream replies with Hotwire. The generators give you a working chat UI. Watch the two-minute demo.
    </p>

    <div class="home-demo-frame home-rails-demo-frame" data-demo-video>
      <div class="home-demo-terminal" aria-hidden="true"><code><span class="term-green">$</span> <% if version&.kind == "next" %>bundle add ruby_llm --git https://github.com/crmne/ruby_llm --branch main<% else %>bundle add ruby_llm --version <%= site.gem_version %><% end %>
<span class="term-green">$</span> bin/rails generate ruby_llm:install
<span class="term-green">$</span> bin/rails db:migrate
<span class="term-green">$</span> bin/rails generate ruby_llm:chat_ui

<span class="term-green">create</span>  app/models/chat.rb
<span class="term-green">create</span>  app/models/message.rb
<span class="term-green">create</span>  app/controllers/chats_controller.rb
<span class="term-green">create</span>  app/views/chats/show.html.erb
<span class="term-green">create</span>  app/jobs/chat_response_job.rb

<span class="term-green">$</span> bin/rails server
=> Booting Puma
=> Rails application starting on http://localhost:3000
~ <span class="term-cursor"></span></code></div>
      <video class="home-demo-video" preload="metadata" playsinline>
        <source src="https://github.com/user-attachments/assets/65422091-9338-47da-a303-92b918bd1345" type="video/mp4">
      </video>
      <button class="home-play-button" type="button" aria-label="Play the two-minute RubyLLM Rails demo">
        <span aria-hidden="true"></span>
      </button>
      <img class="home-demo-avatar" src="assets/images/founder/carmine.jpg" alt="" aria-hidden="true">
    </div>
  </div>

  <div class="home-code-grid home-code-grid--columns home-rails-code-grid">

<pre class="ruby home-code-card md" data-title="Save chats with Active Record" data-href="rails-persistence/#two-application-models" data-doc-title="Rails persistence">class Chat &lt; ApplicationRecord
  acts_as_chat
end

chat = Chat.create! model: &quot;<%= site.models.anthropic_opus %>&quot;
chat.ask &quot;What&#39;s in this file?&quot;, with: &quot;report.pdf&quot;
chat.messages.last.content</pre>

<pre class="text home-code-card md" data-title="A place for everything in app/" data-href="rails-generators/#conventional-directory-structure" data-doc-title="Conventional directory structure">app/
├── agents/     support_agent.rb
├── tools/      issue_refund.rb
├── schemas/    product_schema.rb
├── prompts/    support_agent/
├── skills/     invoices/SKILL.md
├── sandboxes/  workspace_sandbox.rb
├── mcp/        linear.rb
├── evals/      support_evaluation.rb
└── judges/     urgency_judge.rb</pre>

  </div>

  <div class="home-code-cta">
    <p><a href="docs/advanced/rails-generators_md.html#generators">Generators</a> create each piece where Rails expects it.
      Store files with <a href="docs/advanced/rails-generators_md.html#setting-up-active-storage">Active Storage</a>
      and write your prompts in <a href="docs/getting-started/agents_md.html#keeping-instructions-in-prompt-templates">ERB templates</a>.
      Use <a href="docs/advanced/rails-streaming_md.html#full-streaming-implementation">Turbo Streams</a> to show replies
      and <a href="docs/advanced/durable-agents_md.html">Active Job</a> to run agents in the background,
      one process per chat, with <a href="docs/tools/tool-execution_md.html#questions-in-rails">questions and approvals</a> that survive restarts.
    </p>
    <div class="home-code-cta-actions">
      <a class="home-button home-button--solid home-button--rails" href="docs/getting-started/rails_md.html">Read the Rails guide</a>
    </div>
  </div>
</section>

<section id="code-examples" class="home-section home-code-section">
  <div class="home-section-inner">
    <h2 class="home-heading">Start with one line.<br>Add files, tools, and agents</h2>
    <p class="home-lead">
      Everything above is built on one chat API. Follow it from your first question to your first agent.
    </p>
  </div>

  <div class="home-steps">
    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Just ask</h3>
        <p class="home-step-desc">Ask a question, then ask again. The chat keeps the conversation history, so every follow-up has context.</p>
        <a class="home-step-link" href="docs/getting-started/chat_md.html">Chat guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">chat = RubyLLM.chat
chat.ask &quot;What&#39;s the best way to learn Ruby?&quot;
# Build small things you care about...

chat.ask &quot;What should I build first?&quot;
# A command-line tool for something you do every day...</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Stream responses</h3>
        <p class="home-step-desc">Pass a block to display the response as it arrives, in your terminal or a Rails view.</p>
        <a class="home-step-link" href="docs/core-features/streaming_md.html">Streaming guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">chat = RubyLLM.chat
chat.ask &quot;Tell me a story about Ruby&quot; do |chunk|
  print chunk.content
end</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Send files</h3>
        <p class="home-step-desc">Ask about an image, a recording, or a PDF. Pass local paths, URLs, or several files at once with <code>with:</code> and RubyLLM prepares them for the model.</p>
        <a class="home-step-link" href="docs/core-features/attachments_md.html">Attachments guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">chat = RubyLLM.chat(model: &quot;<%= site.models.gemini_current %>&quot;)
chat.ask &quot;What&#39;s in this image?&quot;, with: &quot;ruby_conf.jpg&quot;
chat.ask &quot;Summarize&quot;, with: &quot;https://example.com/q3.pdf&quot;
chat.ask &quot;Recap this call&quot;, with: [&quot;call.wav&quot;, &quot;notes.pdf&quot;]</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Give the model tools</h3>
        <p class="home-step-desc">Describe a tool in a Ruby class and implement <code>execute</code>. RubyLLM runs the tool calls and sends the results back to the model.</p>
        <a class="home-step-link" href="docs/getting-started/tools_md.html">Tools guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">class Weather &lt; RubyLLM::Tool
  description &quot;Get current weather&quot;

  def execute(latitude:, longitude:)
    url = &quot;https://api.open-meteo.com/v1/forecast&quot;
    query = { latitude:, longitude:, current_weather: true }
    JSON.parse(Faraday.get(url, query).body)
  end
end

chat.with_tools(Weather).ask &quot;What&#39;s the weather in Berlin?&quot;</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Get structured output</h3>
        <p class="home-step-desc">Define the fields you want in a Ruby schema. Read the result as a Hash with <code>response.parsed</code>.</p>
        <a class="home-step-link" href="docs/core-features/structured-output_md.html">Structured output guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">class ProductSchema &lt; Schematist::Schema
  string :name
  number :price
  array :features do
    string
  end
end

response = chat.with_schema(ProductSchema)
               .ask &quot;Analyze this&quot;, with: &quot;product.txt&quot;
response.parsed[&quot;features&quot;]</pre>

</div>
    </div>

    <div class="home-step">
      <div class="home-step-text">
        <h3 class="home-step-title">Define an agent</h3>
        <p class="home-step-desc">Give an agent its model, instructions, and tools in a Ruby class. In Rails, it saves its conversation, and <code>find</code> picks it up again in any request or job.</p>
        <a class="home-step-link" href="docs/getting-started/agents_md.html">Agents guide</a>
      </div>
      <div class="home-step-code home-code-grid home-code-grid--bare">

<pre class="ruby home-code-card">class SupportAgent &lt; RubyLLM::Agent
  chat_class Chat
  model &quot;<%= site.models.default_chat %>&quot;
  instructions &quot;Refund unopened items within 30 days.&quot;
  tools LookupOrder, IssueRefund
end

SupportAgent.find(chat_id).ask &quot;Where&#39;s my refund?&quot;</pre>

</div>
    </div>
  </div>

  <div class="home-code-cta">
    <div class="home-code-cta-actions">
      <a class="home-button home-button--solid home-button--guides" href="docs/getting-started/getting-started_md.html">Build your first feature</a>
    </div>
  </div>
</section>

<section id="coding-assistants" class="home-section home-band">
  <div class="home-section-inner">
    <h2 class="home-heading">Ready for your coding agent</h2>
    <p class="home-lead">
      The RubyLLM gem includes a skill for your coding agent. Give it the API, examples, and Rails conventions that match your application.
    </p>

    <div class="home-skill-install home-code-grid home-code-grid--bare">

<pre class="sh home-code-card">gem exec skill add &quot;$(bundle show ruby_llm)&quot; --skill rubyllm --agents coding</pre>

</div>

    <p class="home-small-note">
      Run this from your application after installing RubyLLM. <code>--agents coding</code> installs it for the coding assistants your project uses, and keeps it out of your app's <code>app/skills</code>.
      <a href="docs/reference/ai-coding-assistants_md.html">Skill setup and updates</a>
    </p>
  </div>
</section>

<section class="home-section home-companies-section">
  <div class="home-section-inner">
    <h2 class="home-heading">Built with RubyLLM</h2>
    <p class="home-lead">
      Used in production by the teams behind these products.
    </p>

    <div class="home-company-logos" aria-label="Companies using RubyLLM">
      <%-
        url = ->(path) { path.to_s.include?("://") || path.to_s.start_with?("data:") ? path : path.to_s.delete_prefix("/") }
        size = ->(path) { include("image_size.html", path: path).strip }
        slug = ->(name) { name.to_s.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-\z/, "") }
      -%>
      <%- data.company_logos_featured.each do |company| -%>
      <%- if company.mark -%>
      <div class="home-company-logo home-company-logo--layered" data-company="<%= slug.(company.name) %>">
        <img class="logo-layer-color" src="<%= url.(company.mark) %>" <%= size.(company.mark) %> loading="lazy" alt="" aria-hidden="true">
        <img class="logo-layer-text" src="<%= url.(company.text) %>" <%= size.(company.text) %> loading="lazy" alt="<%= company.name %>">
      </div>
      <%- elsif company.light && company.dark -%>
      <div class="home-company-logo home-company-logo--theme-swap" data-company="<%= slug.(company.name) %>">
        <img class="logo-light" src="<%= url.(company.light) %>" <%= size.(company.light) %> loading="lazy" alt="<%= company.name %>">
        <img class="logo-dark" src="<%= url.(company.dark) %>" <%= size.(company.dark) %> loading="lazy" alt="<%= company.name %>">
      </div>
      <%- else -%>
      <div class="home-company-logo" data-company="<%= slug.(company.name) %>">
        <img src="<%= url.(company.src) %>" <%= size.(company.src) %> loading="lazy" alt="<%= company.name %>">
      </div>
      <%- end -%>
      <%- end -%>
    </div>

    <p class="home-small-note">
      Using RubyLLM?
      <a href="https://tally.so/r/3Na02p" target="_blank" rel="noreferrer">Get featured</a>
      or
      <a href="https://github.com/sponsors/crmne" target="_blank" rel="noreferrer">Sponsor us</a>
    </p>
  </div>
</section>

<section class="home-section home-band home-companies-section home-sponsors-section" aria-labelledby="sponsors">
  <div class="home-section-inner">
    <h2 id="sponsors" class="home-heading">Gold sponsors</h2>
    <p class="home-lead">Their support helps fund RubyLLM's development. Thank you for investing in AI for Ruby.</p>
    <div class="home-company-logos home-sponsor-logos" aria-label="RubyLLM gold sponsors">
      <%- data.sponsors.each do |sponsor| -%>
      <a class="home-company-logo" data-company="<%= slug.(sponsor.name) %>" href="<%= sponsor.url %>" target="_blank" rel="sponsored noopener noreferrer">
        <img src="<%= url.(sponsor.logo) %>" <%= size.(sponsor.logo) %> alt="<%= sponsor.name %>" loading="lazy">
      </a>
      <%- end -%>
    </div>
    <p class="home-small-note"><a href="https://github.com/sponsors/crmne">Become a sponsor</a></p>
  </div>
</section>

<section class="home-section home-love-section" data-love-carousel>
  <div class="home-section-inner">
    <h2 class="home-heading">Why Rubyists choose RubyLLM</h2>
  </div>

  <div class="home-love-stage">
    <div class="home-love-grid">
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/jorge-manrubia.webp" width="48" height="48" loading="lazy" alt="Jorge Manrubia"><strong>Jorge Manrubia</strong><small>Principal Programmer, 37signals</small></header>
      <p>We are using OpenAI API using the fantastic RubyLLM gem from @paolino.</p>
    </article>
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/nick-warwick.webp" width="48" height="48" loading="lazy" alt="Nick Warwick"><strong>Nick Warwick</strong><small>Founding Engineer, Nodal Networks</small></header>
      <p>Our Langgraph agent was failing. I took a gamble and rebuilt it using RubyLLM. Not only was it far simpler, it performed better.</p>
    </article>
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/brendan-samek.webp" width="48" height="48" loading="lazy" alt="Brendan Samek"><strong>Brendan Samek</strong><small>Founding Software Engineer, Build Canada</small></header>
      <p>It feels natural. At Yuma, serving over 100,000 end users, our unified AI interface had accumulated so much cruft. RubyLLM is so much nicer than all of that.</p>
    </article>
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/aaron-snyder.webp" width="48" height="48" loading="lazy" alt="Aaron Snyder"><strong>Aaron Snyder</strong><small>CTO / Co-founder, Corepilot</small></header>
      <p>We got our proof of concept up in one day and the first beta in about a week. Really impressive.</p>
    </article>
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/joe-leo.webp" width="48" height="48" loading="lazy" alt="Joe Leo"><strong>Joe Leo</strong><small>Founder/CEO, Def Method</small></header>
      <p>Most tools add layers. This one removes them. It keeps the mental load low.</p>
    </article>
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/cole-robertson.webp" width="48" height="48" loading="lazy" alt="Cole Robertson"><strong>Cole Robertson</strong><small>Co-founder and CTO, dScribe AI</small></header>
      <p>The speed of development and the closest thing to the AI SDK in JavaScript land. Easiest Rails integration.</p>
    </article>
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/philippe-lehoux.webp" width="48" height="48" loading="lazy" alt="Philippe Lehoux"><strong>Philippe Lehoux</strong><small>CEO, Missive</small></header>
      <p>Multi-provider support. Agentic loop support. Can we sponsor?</p>
    </article>
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/hamid-siddiqui.webp" width="48" height="48" loading="lazy" alt="Hamid Siddiqui"><strong>Hamid Siddiqui</strong><small>Founder, ReelMoney</small></header>
      <p>I replaced my internal provider implementation with RubyLLM and it just worked nicely. Deleted a lot of code.</p>
    </article>
    <article class="home-love-card" data-love-card>
      <header><img src="assets/images/home/testimonials/people/marc-kohlbrugge.webp" width="48" height="48" loading="lazy" alt="Marc Köhlbrugge"><strong>Marc Köhlbrugge</strong><small>Founder/CEO, Startup Jobs</small></header>
      <p>Ruby-esque DSL and the right level of abstraction: composable, flexible on architecture, opinionated on lower-level implementation.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/kieran-klaassen.webp" width="48" height="48" loading="lazy" alt="Kieran Klaassen"><strong>Kieran Klaassen</strong><small>Founder, Cora</small></header>
      <p>Love deleting code when adding a library, and love the thought that goes into the gem.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/elvinas-predkelis.webp" width="48" height="48" loading="lazy" alt="Elvinas Predkelis"><strong>Elvinas Predkelis</strong><small>CEO, Primevise</small></header>
      <p>RubyLLM is pretty much the devise of this generation. Adding it to any application is pretty much a no-brainer.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/axel-grubba.webp" width="48" height="48" loading="lazy" alt="Axel Grubba"><strong>Axel Grubba</strong><small>Founder, Crevio</small></header>
      <p>Love how Ruby-like it feels. The DSL is incredibly intuitive and follows all the conventions I would expect.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/luis-ezcurdia.webp" width="48" height="48" loading="lazy" alt="Luis Ezcurdia"><strong>Luis Ezcurdia</strong><small>Software Engineer</small></header>
      <p>RubyLLM is awesome, easy and intuitive. You should try it, even if you don’t work with Ruby.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/chris-sonnier.webp" width="48" height="48" loading="lazy" alt="Chris Sonnier"><strong>Chris Sonnier</strong><small>Ruby/Rails Engineer</small></header>
      <p>If you can find a better Ruby AI library than RubyLLM, I will only write JavaScript for the rest of the year!</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/mauro-eldritch.webp" width="48" height="48" loading="lazy" alt="Mauro Eldritch"><strong>Mauro Eldritch</strong><small>Founder, BCA LTD</small></header>
      <p>We built our own quick and dirty wrapper, then your project came up and rocked it.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/ruslan-leteyski.webp" width="48" height="48" loading="lazy" alt="Ruslan Leteyski"><strong>Ruslan Leteyski</strong><small>CEO, Zipchat</small></header>
      <p>Implementation-agnostic access to models helps us simplify our flow and experiment with agentic systems.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/jonathan-satovsky.webp" width="48" height="48" loading="lazy" alt="Jonathan Satovsky"><strong>Jonathan Satovsky</strong><small>CEO, FinDash</small></header>
      <p>When a tool removes noise instead of adding it, you get to stay focused on the real work.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/rich-chetwynd.webp" width="48" height="48" loading="lazy" alt="Rich Chetwynd"><strong>Rich Chetwynd</strong><small>Generalist, Bunny Inc</small></header>
      <p>Super easy way to start adding magic to our app. Love the speed of improvements.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/ale-solano.webp" width="48" height="48" loading="lazy" alt="Ale Solano"><strong>Ale Solano</strong><small>Software Engineer, OpenRegulatory</small></header>
      <p>Just having a framework to structure all our LLM processes is gigantic value. Tool integration works like a charm.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/eric-wright.webp" width="48" height="48" loading="lazy" alt="Eric Wright"><strong>Eric Wright</strong><small>Chief Content Officer, GTM Delta</small></header>
      <p>It just works. I do not want to keep dealing with wrappers and fast-moving provider changes.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/hadrien-blanc.webp" width="48" height="48" loading="lazy" alt="Hadrien Blanc"><strong>Hadrien Blanc</strong><small>Freelancer, Hadrien Blanc Innovation</small></header>
      <p>I delivered a lot of value to my customers because of your work.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/dewayne-vanhoozer.webp" width="48" height="48" loading="lazy" alt="Dewayne VanHoozer"><strong>Dewayne VanHoozer</strong><small>The MadBomber, MadBomber Software</small></header>
      <p>Letting someone else manage the fast-moving infrastructure of the LLM API landscape allowed me to focus on applications.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/john-desilva.webp" width="48" height="48" loading="lazy" alt="John DeSilva"><strong>John DeSilva</strong><small>Chief Architect, Revela</small></header>
      <p>Really solid overall, well thought out, and seamless across Rails model-backed chats and one-off chats.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/angel-mendez.webp" width="48" height="48" loading="lazy" alt="Angel Mendez"><strong>Angel Mendez</strong><small>CEO, Yato</small></header>
      <p>My clients and my clients&#39; clients are very happy because we can iterate and improve our system quickly.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/nina-revko.webp" width="48" height="48" loading="lazy" alt="Nina Revko"><strong>Nina Revko</strong><small>Senior Software Engineer, Instrumentl</small></header>
      <p>RubyLLM made the future of Ruby and AI feel easier, more accessible, and completely within reach.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/daniel-friis.webp" width="48" height="48" loading="lazy" alt="Daniel Friis"><strong>Daniel Friis</strong><small>Creator, Schematist</small></header>
      <p>Foundational tooling for working with AI in Ruby and Rails applications.</p>
    </article>
    <article class="home-love-card" data-love-card hidden>
      <header><img src="assets/images/home/testimonials/people/giovapanasiti.webp" width="48" height="48" loading="lazy" alt="Giovanni Panasiti"><strong>Giovanni Panasiti</strong><small>Co-founder, Consultala</small></header>
      <p>I’m kinda fitting RubyLLM into all of my projects.</p>
    </article>
    </div>
    <nav class="home-love-controls" aria-label="User testimonials">
      <button class="home-love-nav home-love-nav--prev" type="button" data-love-prev aria-label="Previous quotes"><span aria-hidden="true"></span></button>
      <button class="home-love-nav home-love-nav--next" type="button" data-love-next aria-label="Next quotes"><span aria-hidden="true"></span></button>
    </nav>
  </div>

  <p class="home-small-note">
    Using RubyLLM?
    <a href="https://tally.so/r/3Na02p" target="_blank" rel="noreferrer">Share your story</a>!
    Takes 5 minutes.
  </p>
</section>

<section class="home-section home-band home-ready-section">
  <div class="home-section-inner">
    <h2 class="home-heading">Give it a try</h2>

    <div class="home-code-grid home-code-grid--bare home-ready-code">

<pre class="ruby home-code-card">RubyLLM.chat.ask &quot;Hello, Ruby!&quot;</pre>

</div>

    <div class="home-ready-actions">
      <a class="home-button home-button--solid home-button--gem" href="docs/getting-started/getting-started_md.html#installation">Install the gem</a>
      <a class="VPButton medium alt VPMetricButton home-hero-metric-button home-hero-star-link" href="https://github.com/crmne/ruby_llm" aria-label="Star crmne/ruby_llm on GitHub" target="_blank" rel="noreferrer noopener" data-github-star-repo="crmne/ruby_llm" data-github-star-show-count="true">
        <span class="VPMetricButtonIcon vpi-social-github" aria-hidden="true"></span>
        <span>Star on GitHub</span>
        <span class="home-hero-star-count VPMetricButtonCount" data-vp-github-star-count aria-hidden="true">...</span>
      </a>
    </div>
  </div>
</section>

</div>
