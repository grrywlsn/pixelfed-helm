# Stage 1: Build stage
# 8.5.13 fixes the 19 Nov 2026 security release (CVE-2026-129289 PHP-FPM request smuggling,
# CVE-2026-129474, CVE-2026-129496, CVE-2026-115560, ...). 8.5.12 fixed PHP2Shell
# (CVE-2026-109618, CVE-2026-109619). Alpine 3.20 images stopped at PHP 8.4.8.
FROM php:8.6.1-fpm-alpine3.24 AS build

# renovate: datasource=github-releases depName=pixelfed/pixelfed
ARG PIXELFED_VERSION="v0.16.0-beta1"
# ARG PIXELFED_VERSION="b68cc2c93086e9fc3bc44eb632410cd435610e41"

# renovate: datasource=github-releases depName=phpredis/phpredis versioning=regex:^(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)(?:RC(?<prerelease>\d+))?$
ARG PHPREDIS_VERSION="6.4.0RC3"
# Imagick 3.8.1 does not compile on PHP 8.6 (XtOffsetOf was removed from the Zend API);
# build from a master commit carrying the PHP 8.6 fixes until a release ships them.
ARG IMAGICK_COMMIT="6e058f221ce6e51173608b99da6e47e45b621934"

# Install build dependencies
RUN apk add --no-cache \
    autoconf \
    bash \
    curl \
    g++ \
    gcc \
    git \
    imagemagick-dev \
    libjpeg-turbo-dev \
    libpng-dev \
    libwebp-dev \
    libzip-dev \
    make \
    nodejs \
    npm \
    oniguruma-dev \
    postgresql-dev \
    unzip \
    && rm -rf /var/cache/apk/*

# Install PHP extensions
RUN docker-php-ext-configure gd --with-jpeg --with-webp && \
    docker-php-ext-install -j$(nproc) \
    bcmath \
    exif \
    gd \
    intl \
    mbstring \
    pdo_pgsql \
    pgsql \
    zip

# Install Redis and Imagick PHP extensions from source.
# PHP 8.6 images no longer ship pecl (and install-php-extensions shells out to pecl),
# so compile both extensions with docker-php-ext-install instead.
RUN wget -q "https://github.com/phpredis/phpredis/archive/refs/tags/${PHPREDIS_VERSION}.tar.gz" -O /tmp/phpredis.tar.gz \
    && wget -q "https://github.com/Imagick/imagick/archive/${IMAGICK_COMMIT}.tar.gz" -O /tmp/imagick.tar.gz \
    && tar -xzf /tmp/phpredis.tar.gz -C /tmp \
    && tar -xzf /tmp/imagick.tar.gz -C /tmp \
    && docker-php-source extract \
    && mv "/tmp/phpredis-${PHPREDIS_VERSION}" /usr/src/php/ext/redis \
    && mv "/tmp/imagick-${IMAGICK_COMMIT}" /usr/src/php/ext/imagick \
    && docker-php-ext-install redis imagick \
    && docker-php-source delete

# Install pcntl extension
RUN docker-php-ext-configure pcntl --enable-pcntl \
  && docker-php-ext-install pcntl;

# Install Composer
COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

# Set working directory
WORKDIR /var/www/html

# Clone Pixelfed repository
RUN git config --global --add safe.directory /var/www/html
RUN git clone https://github.com/pixelfed/pixelfed.git . \
    && git checkout ${PIXELFED_VERSION}

# Install PHP dependencies
RUN composer install --no-dev --optimize-autoloader  --ignore-platform-reqs

# Build frontend assets into public/build (Vite manifest).
# Pixelfed >= 0.16 renders a 503 "build-missing" page when the manifest is absent.
RUN npm ci --no-audit --no-fund && npm run build

# Stage 2: Production stage
FROM php:8.6.1-fpm-alpine3.24

# Copy runtime dependencies from build stage
COPY --from=build /usr/local/lib/php/extensions/ /usr/local/lib/php/extensions/
COPY --from=build /usr/local/etc/php/conf.d/ /usr/local/etc/php/conf.d/
COPY --from=build /usr/bin/composer /usr/bin/composer

# Install runtime dependencies
RUN apk add --no-cache \
    icu-libs \
    imagemagick \
    libjpeg-turbo \
    libpng \
    libwebp \
    libxpm \
    libzip \
    netcat-openbsd \
    nginx \
    oniguruma \
    postgresql-libs \
    sed \
    shadow

# Set working directory
WORKDIR /var/www/html

# Copy application files
COPY --from=build /var/www/html /var/www/html
COPY --from=build /var/www/html/storage/app/public /var/www/html/storage/app/public-stock

# Modify `config/database.php` and `config/cache.php` to add REDIS_USERNAME and REDIS_PREFIX after REDIS_PASSWORD
RUN sed -i '/REDIS_PASSWORD/ a\            '\''username'\'' => env('\''REDIS_USERNAME'\'', null),' /var/www/html/config/database.php \
    && sed -i '/REDIS_PASSWORD/ a\            '\''prefix'\''   => env('\''REDIS_PREFIX'\'', '\''pixelfed_'\''),' /var/www/html/config/database.php \
    && sed -i '/REDIS_PASSWORD/ a\                '\''prefix'\''   => env('\''REDIS_PREFIX'\'', '\''pixelfed_'\''),' /var/www/html/config/cache.php \
    && sed -i '/REDIS_PASSWORD/ a\                '\''username'\'' => env('\''REDIS_USERNAME'\'', null),' /var/www/html/config/cache.php

# Set permissions
RUN usermod -u 1000 www-data && groupmod -g 1000 www-data
RUN mkdir -p /var/lib/nginx/logs /var/lib/nginx/tmp /var/cache/nginx  /var/run/nginx && touch /var/run/nginx.pid && touch /etc/nginx/nginx.conf
RUN chown -R www-data:www-data /var/lib/nginx /var/www/html /var/cache/nginx /var/log/nginx /var/run/nginx /var/run/nginx.pid /etc/nginx/nginx.conf
USER www-data

# Copy nginx configuration + start script into the container
COPY nginx.conf /etc/nginx/nginx.conf
COPY start.sh /usr/local/bin/start.sh
COPY php.ini /usr/local/etc/php/php.ini
COPY pool-override.conf /usr/local/etc/php-fpm.d/www.conf

# Expose port
EXPOSE 8080 9000

# Start PHP-FPM
CMD ["/bin/sh", "/usr/local/bin/start.sh"]
