# Minimal, self-hosted services

This is an experiment for a minimal self-hosted stack, that is trying to serve what one person needs out of a cloud environment.
Nowhere near complete, right now it works as a media center. It should be light enough to run on a raspberry pi, or a small VPS.
My personal setup is an older dell laptop, with an external hard drive.

Included:
- An application manager.
- a software stack that handles routing for you
- one click install services
- basic security systems (fail2ban, authorization)
- automatic connection security (tunnels, https)

## Connectivity
The built-in connection methods have been known to work with the same configurations.
Anywherelan is secure, and works out of the box.
Port forwarding can give you better speeds (no proxies for your connection).
Cloudflare tunnel is included because you can set up rules in their gui without touching local files. (chat or games)

### Anywherelan

Anywherelan's admin panel is accessible on 127.0.0.1:8080 on the host computer. Nothing else is exposed.
HTTPS is also disabled in this mode, because there is no way to get a trusted certificate for a local address.
This is enabled by default, unless something else was configured.

### NOIP

[NoIp](https://www.noip.com/) can be configured in the image to access the services. You need to manage the port forwarding on your router yourself for this!
In the env file you need to fill out:
DOMAIN=
NOIP_HOSTNAMES=
NOIP_USERNAME=
NOIP_PASSWORD=
ACME_EMAIL=

### Cloudflare tunnel

Cloudflare tunnels can also be autoconfigured, by filling out these variables in the .env file:
CLOUDFLARE_TUNNEL_TOKEN=
DOMAIN=

At the very least you need an ingress rule for port 8443. This may not work well with game servers and other things that need custom ports.
Not fully tested, and may not work properly.

## Navigation:

Every page has a dynamic sidebar added to them, that contains the links to every application.

![img_1.png](img_1.png)
![img.png](img.png)
You can use this to navigate.

For jellyfin, if you logged out manually, you can log back in by visiting the page again from the sidebar.

# Termux

Termux is an android app that gives you linux environment without rooting the phone. (rooting it and installing an actual linux system is more ideal)
It can let you run this service on unrooted android. 
https://termux.dev/en/
https://f-droid.org/packages/com.termux/
https://play.google.com/store/apps/details?id=com.termux&hl=en-US&pli=1

Running the `termux.sh` file on your unrooted android inside gives you the same full stack that is normally acquired by either running the release compose file, 
or the [ISO](https://github.com/Frontrider/local-host-arch). 
Note that this will NOT handle sandboxing, and logins may also be semi-compromised based on what was exposed. 

It still lets you use your phone to run this software on available hardware. (smartphones just from the last 5-6 years are more than strong enough to serve as personal servers)


You can run this command in termux to install 
```bash
curl -fsSL https://raw.githubusercontent.com/Frontrider/minimal-self-host/master/termux.sh -o "./termux.sh" && bash "./termux.sh"
```

This is highly experimental and is constantly being updated.
# Disclosure

Yes, I did use an llm for this, because the number of files I needed to edit while still doing trial and error took too long.
I'm also using it as a tool to combat my exhaustion. This version is the result of a few years of experimentation and I needed a bit of help to accelerate the final assembly.
There are a lot of different decisions in here that no llm will ever give to you as an option.

99% of this project is also repeated configuration, writing the same file over and over again is not work for a human.
