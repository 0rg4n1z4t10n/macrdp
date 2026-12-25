#!/usr/bin/env python3
"""Someone in the middle: takes TLS connections with a certificate of its own and passes everything on to macrdp.

    middle.py PORT MACRDP_PORT CERTIFICATE KEY
"""
import asyncio
import ssl
import sys


async def pump(source, to):
    try:
        while data := await source.read(65536):
            to.write(data)
            await to.drain()
    except (ConnectionError, ssl.SSLError):
        pass
    to.close()


async def main():
    port, onward, certificate, key = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
    here = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    here.load_cert_chain(certificate, key)
    there = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    there.check_hostname = False
    there.verify_mode = ssl.CERT_NONE

    async def passes(reader, writer):
        up_reader, up_writer = await asyncio.open_connection("127.0.0.1", onward, ssl=there)
        await asyncio.gather(pump(reader, up_writer), pump(up_reader, writer))

    server = await asyncio.start_server(passes, "127.0.0.1", port, ssl=here)
    async with server:
        await server.serve_forever()


asyncio.run(main())
