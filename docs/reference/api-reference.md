# API Reference

<p class="fs-6 fw-300">RDoc documentation for every public RubyLLM class and method</p>

The [API reference](rdoc-ref:RubyLLM) opens on the RubyLLM module, with the framework's entry points and examples. Each class and method documents its arguments, return value, and behavior.

| Build with | Reference |
| --- | --- |
| Conversations and structured responses | [Chat](rdoc-ref:RubyLLM::Chat), [Message](rdoc-ref:RubyLLM::Message) |
| Tools and agents | [Tool](rdoc-ref:RubyLLM::Tool), [Agent](rdoc-ref:RubyLLM::Agent) |
| Images, video, and speech | [Image](rdoc-ref:RubyLLM::Image), [Video](rdoc-ref:RubyLLM::Video), [Speech](rdoc-ref:RubyLLM::Speech) |
| Transcription, OCR, and moderation | [Transcription](rdoc-ref:RubyLLM::Transcription), [OCR](rdoc-ref:RubyLLM::OCR), [Moderation](rdoc-ref:RubyLLM::Moderation) |
| Search and retrieval | [Embedding](rdoc-ref:RubyLLM::Embedding), [Rerank](rdoc-ref:RubyLLM::Rerank) |
| Rails records | [ActiveRecord::ActsAs](rdoc-ref:RubyLLM::ActiveRecord::ActsAs) |
| Models and configuration | [Models](rdoc-ref:RubyLLM::Models), [Configuration](rdoc-ref:RubyLLM::Configuration), [Context](rdoc-ref:RubyLLM::Context) |
| Usage and background processing | [Tokens](rdoc-ref:RubyLLM::Tokens), [Cost](rdoc-ref:RubyLLM::Cost), [Batch](rdoc-ref:RubyLLM::Batch) |

<% api = "#{site.url}/#{'next/' if version&.kind == 'next'}api" %>
For Markdown, start with [RubyLLM.md](<%= api %>/RubyLLM.md) or the [class index](<%= api %>/index.md). Every HTML class page has a matching `.md` page.

The reference is generated from source comments with RDoc. Install the documentation bundle once, then build the reference locally.

```sh
BUNDLE_GEMFILE=docs/Gemfile bundle install
bundle exec rake rdoc
```
