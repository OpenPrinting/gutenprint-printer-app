FROM quay.io/fedora/fedora:45 AS builder

RUN dnf install -y 'dnf-command(builddep)' \
    && dnf --enablerepo=\*source* builddep -y libcupsfilters libppd \
    && dnf install -y \
    autoconf \
    automake \
    avahi-devel \
    cups-devel \
    gcc \
    gcc-c++ \
    gettext-devel \
    git \
    gnutls-devel \
    gutenprint-cups \
    libexif-devel \
    libjpeg-turbo-devel \
    libjxl-devel \
    libpng-devel \
    libtiff-devel \
    libtool \
    libusb1-devel \
    make \
    pam-devel \
    perl-interpreter \
    pkgconf-pkg-config \
    poppler-devel \
    qpdf-devel \
    which \
    zlib-devel \
    && dnf clean all

WORKDIR /build

RUN git clone --depth 1 --recurse-submodules https://github.com/OpenPrinting/libcups.git \
    && cd libcups \
    && ./configure --prefix=/usr --libdir=/usr/lib64 \
    && make -j"$(nproc)" \
    && make install

# PAPPL 1.4.x with the fix for servers which do not run as root: waiting jobs
# are kept over a restart (michaelrsweet/pappl#468). As in the Snap, raise the
# number of vendor-specific options from 32 to 256, as Gutenprint's expert PPDs
# need more than 32.
RUN pappl_revision=d08955276a37ed2b8c48335ad13401e2480a5358 \
    && git init pappl \
    && cd pappl \
    && git fetch --depth 1 https://github.com/michaelrsweet/pappl.git "$pappl_revision" \
    && git checkout --detach FETCH_HEAD \
    && test "$(git rev-parse HEAD)" = "$pappl_revision" \
    && perl -pi -e 's/(define\s+PAPPL_MAX_VENDOR\s+)32\b/${1}256/' pappl/printer.h \
    && grep -Eq 'define[[:space:]]+PAPPL_MAX_VENDOR[[:space:]]+256' pappl/printer.h \
    && ./configure --prefix=/usr --libdir=/usr/lib64 --enable-libusb --with-dnssd=avahi \
    && make -j"$(nproc)" \
    && make install

RUN git clone --depth 1 --recurse-submodules https://github.com/michaelrsweet/pdfio.git \
    && cd pdfio \
    && ./configure --prefix=/usr --libdir=/usr/lib64 \
    && make -j"$(nproc)" \
    && make install

RUN git clone --depth 1 https://github.com/OpenPrinting/libcupsfilters.git \
    && cd libcupsfilters \
    && ./autogen.sh \
    && ./configure --prefix=/usr --libdir=/usr/lib64 --disable-mutool \
    && make -j"$(nproc)" \
    && make install

RUN git clone --depth 1 https://github.com/OpenPrinting/libppd.git \
    && cd libppd \
    && ./autogen.sh \
    && ./configure --prefix=/usr --libdir=/usr/lib64 --disable-mutool \
    && make -j"$(nproc)" \
    && make install

RUN git clone --depth 1 https://github.com/OpenPrinting/pappl-retrofit.git \
    && cd pappl-retrofit \
    && ./autogen.sh \
    && ./configure --prefix=/usr --libdir=/usr/lib64 \
    && make -j"$(nproc)" \
    && make install

COPY . /build/gutenprint-printer-app
WORKDIR /build/gutenprint-printer-app
# Use Gutenprint's version for the application. The Makefile expects a
# version number with four parts.
RUN version="$(rpm -q --qf '%{VERSION}' gutenprint-cups)-1" \
    && mkdir -p /usr/lib/cups \
    && make clean \
    && make -j"$(nproc)" VERSION="$version" \
    && make install VERSION="$version" DESTDIR=/rootfs


FROM quay.io/fedora/fedora-minimal:45

# Replace the labels of the base image
LABEL org.opencontainers.image.title="gutenprint-printer-app" \
    org.opencontainers.image.description="Gutenprint Printer Application" \
    org.opencontainers.image.source="https://github.com/OpenPrinting/gutenprint-printer-app" \
    org.opencontainers.image.url="https://github.com/OpenPrinting/gutenprint-printer-app" \
    org.opencontainers.image.vendor="OpenPrinting" \
    org.opencontainers.image.version="" \
    org.opencontainers.image.licenses=""

# Gutenprint comes from Fedora. Its rastertogutenprint reads whole raster
# lines since 5.3.5-10, as needed with CUPS 2.4.21.
RUN microdnf install -y --nodocs --setopt=install_weak_deps=0 \
    avahi-libs \
    cups \
    cups-libs \
    ghostscript \
    gnutls \
    'gutenprint-cups >= 5.3.5-10' \
    libexif \
    libjpeg-turbo \
    libjxl \
    libpng \
    libtiff \
    libusb1 \
    poppler \
    qpdf-libs \
    shadow-utils \
    && microdnf clean all

COPY --from=builder /usr/lib64/libcups3*.so* /usr/lib64/
COPY --from=builder /usr/lib64/libpappl*.so* /usr/lib64/
COPY --from=builder /usr/lib64/libpdfio*.so* /usr/lib64/
COPY --from=builder /usr/lib64/libcupsfilters*.so* /usr/lib64/
COPY --from=builder /usr/lib64/libppd*.so* /usr/lib64/
COPY --from=builder /rootfs/ /
COPY --from=builder /usr/share/legacy-printer-app/testpage.pdf /usr/share/gutenprint-printer-app/testpage.pdf

# Stop the build if a library is missing
RUN ldconfig \
    && for file in /usr/bin/gutenprint-printer-app \
        /usr/lib/cups/backend/gutenprint53+usb \
        /usr/lib/cups/driver/gutenprint.5.3 \
        /usr/lib/cups/filter/rastertogutenprint.5.3; do \
        if ldd "$file" | grep "not found"; then \
            echo "missing libraries for $file" >&2; \
            exit 1; \
        fi; \
    done

# A host UID can write through the image's lp group. Inherit that group
# in new subdirectories, including those created under the PPD directory.
RUN useradd -r -u 1001 -g lp -d /var/run/gutenprint-printer-app -s /sbin/nologin printer-app \
    && mkdir -p /var/run/gutenprint-printer-app /var/spool/gutenprint-printer-app \
        /var/lib/gutenprint-printer-app/ppd \
    && chown -R 1001:lp /var/run/gutenprint-printer-app /var/spool/gutenprint-printer-app \
        /var/lib/gutenprint-printer-app \
    && chmod 2775 /var/run/gutenprint-printer-app /var/spool/gutenprint-printer-app \
        /var/lib/gutenprint-printer-app /var/lib/gutenprint-printer-app/ppd

# Some of the CUPS backends which the application uses are only executable by
# root. Give the app's group access to its own copies.
ENV BACKEND_DIR=/usr/libexec/gutenprint-printer-app/backend
RUN install -d -m 0755 "$BACKEND_DIR" \
    && for backend in dnssd gutenprint53+usb snmp socket usb ipp lpd; do \
        install -m 0750 -g lp "/usr/lib/cups/backend/$backend" "$BACKEND_DIR/$backend" \
            || exit 1; \
    done

USER 1001:lp
WORKDIR /var/run/gutenprint-printer-app

EXPOSE 8000

ENTRYPOINT ["/usr/bin/gutenprint-printer-app"]
CMD ["-o", "server-port=8000", "server"]
