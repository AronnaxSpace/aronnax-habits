# syntax=docker/dockerfile:1
# check=error=true

# Multi-stage Dockerfile serving both flows of the Aronnax Docker stack. The ecosystem's
# docker-compose.yaml (in aronnax-dev, see docs/DOCKER.md there) builds it; by hand:
#
#   docker build -t aronnax-habits .                                  # production image (last stage, the default)
#   docker build --target development -t aronnax-habits:dev .         # dev toolchain image; code is bind-mounted
#
# The production image serves Thruster + Puma on port 80 and needs RAILS_MASTER_KEY set to the contents
# of config/credentials/production.key (keys are never baked into the image, see .dockerignore).

# Make sure RUBY_VERSION matches the Ruby version in .ruby-version
ARG RUBY_VERSION=4.0.10
FROM docker.io/library/ruby:$RUBY_VERSION-slim AS base

# Rails app lives here
WORKDIR /rails

# Install base packages
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y curl libjemalloc2 libvips postgresql-client && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Enable jemalloc for reduced memory usage and latency. RAILS_ENV is deliberately NOT set in this shared
# stage: the development stage must leave it unset, so `rspec` can still select the test environment.
ENV BUNDLE_PATH="/usr/local/bundle" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so"

# Toolchain shared by the development and build stages: compilers for native gems, Node and Yarn
FROM base AS toolchain

RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential git libpq-dev libvips libyaml-dev node-gyp pkg-config python-is-python3 && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Make sure NODE_VERSION matches the Node version in .node-version
ARG NODE_VERSION=24.21.0
ARG YARN_VERSION=1.22.22
ENV PATH=/usr/local/node/bin:$PATH
RUN curl -sL https://github.com/nodenv/node-build/archive/master.tar.gz | tar xz -C /tmp/ && \
    /tmp/node-build-master/bin/node-build "${NODE_VERSION}" /usr/local/node && \
    npm install -g yarn@$YARN_VERSION && \
    rm -rf /tmp/node-build-master

# Development image: the toolchain only, no app code (it is bind-mounted at /rails). Gems and
# node_modules live in named volumes; creating and chowning their mount points here makes freshly
# created volumes writable by the dev user. UID/GID should match the host user owning the checkout.
FROM toolchain AS development

ARG UID=1000
ARG GID=1000
RUN gem install foreman && \
    groupadd --non-unique --gid "${GID}" rails && \
    useradd rails --non-unique --uid "${UID}" --gid "${GID}" --create-home --shell /bin/bash && \
    mkdir -p /rails/node_modules && \
    chown -R rails:rails /rails "${BUNDLE_PATH}"
USER rails

# Compose runs one Procfile.dev process per service (`bin/dev web`, `bin/dev js`, ...)
CMD ["bin/dev"]

# Throw-away build stage for the production image
FROM toolchain AS build

ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_WITHOUT="development:test"

# Install application gems
COPY vendor/* ./vendor/
COPY Gemfile Gemfile.lock ./

RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    # -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
    bundle exec bootsnap precompile -j 1 --gemfile

# Install node modules (yarn v1: --frozen-lockfile fails the build if yarn.lock is out of date)
COPY package.json yarn.lock ./
RUN yarn install --frozen-lockfile

# Copy application code
COPY . .

# Precompile bootsnap code for faster boot times.
# -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
RUN bundle exec bootsnap precompile -j 1 app/ lib/

# Precompiling assets for production without requiring secret RAILS_MASTER_KEY
RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile

RUN rm -rf node_modules

# Final stage for the production image. Keep it LAST, so a plain `docker build` produces it.
FROM base

ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_WITHOUT="development:test"

# Run and own only the runtime files as a non-root user for security
RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash
USER 1000:1000

# Copy built artifacts: gems, application
COPY --chown=rails:rails --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=build /rails /rails

# Entrypoint prepares the database.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

# Start server via Thruster by default, this can be overwritten at runtime
EXPOSE 80
CMD ["./bin/thrust", "./bin/rails", "server"]
