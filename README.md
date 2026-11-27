# Headscale on Railway (not published)

This wrapper deploys and devices can join, but it is not published as a template.
Railway's HTTPS edge drops the `Upgrade: tailscale-control-protocol` request, so devices have to use the plain-http TCP proxy address. The Tailscale client forces TLS on port 443 for any redial within two minutes of the last one, and that port cannot reach Headscale on Railway. After a Headscale restart, connected devices therefore stay cut off from the control server until their own Tailscale daemon is restarted.
