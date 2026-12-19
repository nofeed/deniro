FROM python:3.13-alpine

# The last commit of medallion 3.0.0, whose release on PyPI is older.
# It needs `pkg_resources`, which setuptools 82 removed.
RUN pip install --no-cache-dir "setuptools<81" \
    https://github.com/oasis-open/cti-taxii-server/archive/39e76bf18be5371e9570de7e5f340c3937b69c0d.tar.gz

WORKDIR /srv/medallion
COPY seed.py .
COPY bundles bundles
RUN python seed.py bundles .

EXPOSE 5000
CMD ["medallion", "--host", "0.0.0.0", "--no-conf-dir", "config.json"]
