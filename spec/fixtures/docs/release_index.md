---
layout: home
title: RubyLLM
nav_order: 1
seo:
  title: Ruby AI Framework for LLMs, Agents, Chat and Rails
description: 'RubyLLM is the Ruby AI framework for LLMs: models, tools, agents, sandboxed code, evaluations, and Rails conventions across {{ site.provider_count }} providers.'
permalink: /
redirect_from:
  - /guides/
hero:
  text: 'The Ruby <span class="home-hero-highlight">AI framework</span>'
  tagline: 'Build AI features <em class="home-hero-tagline-highlight">the Ruby way</em>: models, tools, agents, sandboxed code, evaluations, and Rails conventions, designed together, with one consistent API.'
  actions:
    - theme: brand
      class: home-button--guides
      text: Get started
      link: /getting-started/
---

<section id="demo" class="home-section home-demo-section">
  <div class="home-section-inner">
    <div class="home-hero-install home-code-grid home-code-grid--bare" markdown="1">

```sh
{% if site.docs_unreleased %}bundle add ruby_llm --git https://github.com/crmne/ruby_llm --branch main{% else %}bundle add ruby_llm --version {{ site.gem_version }}{% endif %}
```
{: .home-code-card }

</div>

    {% include home_tour.html %}
  </div>
</section>

