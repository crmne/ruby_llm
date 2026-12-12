<div>
<article class="provider-coverage">
<header class="coverage-header">
  <p class="coverage-eyebrow">RubyLLM <%= data.provider_coverage.version %><%= " · Working tree" if data.provider_coverage.working_tree %></p>
  <h1>Additional Provider APIs</h1>
  <p>These additional rows record provider-specific operations, related endpoints, and service boundaries. They are separate from the shared features and do not contribute to the coverage chart.</p>
  <p class="coverage-audit-date">Source audit: <%= data.provider_coverage.audited_on %></p>
  <p><a href="provider-coverage_md.html#coverage-method">How to read this audit</a> · <a href="../../provider-coverage.json" download>Download all audit data</a></p>
</header>

<div>
<%= include "provider_coverage_matrix.html", additional: true, current: true %>
</div>
</article>
</div>
