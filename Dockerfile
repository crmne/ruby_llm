# The image Takt runs this repository's Linux jobs in (specs, RuboCop,
# archspec), on whichever machine is free. It is a development image; the
# gem itself needs no container.
FROM ruby:4.0 AS ci

# rugged, which undercover depends on, builds with cmake and pkg-config. The
# chat UI specs drive Chromium, and the sandbox and code execution specs run
# Bubblewrap and Node. The docs draw their social cards with libvips.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        cmake pkg-config chromium nodejs npm \
        bubblewrap slirp4netns iptables util-linux libvips42 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /workspace

COPY Gemfile ruby_llm.gemspec ./
COPY lib/ruby_llm/version.rb lib/ruby_llm/version.rb
RUN bundle install
