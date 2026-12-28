{
  helpers,
  lib,
  ctx,
  ...
}:
let
  sb = ctx.services.sing-box;

  # Proxy traffic traverses both server ingress (down-mbps) and egress (up-mbps),
  # so either direction is bounded by the server's slower link.
  capBandwidth =
    bw:
    let
      proxyMbps = lib.min bw.up-mbps bw.down-mbps;
    in
    {
      up_mbps = lib.min 50 proxyMbps;
      down_mbps = lib.min 150 proxyMbps;
    };

  brutalCfg = o: { enabled = true; } // capBandwidth o;

  expandAddrs =
    prefix: o:
    let
      parts = lib.partition helpers.network.isIPv4 o.addresses;
      mkClass =
        class:
        lib.imap0 (
          i: address: {
            tag = "${prefix}-${o.name}-${class}${lib.optionalString (i > 0) "-${toString i}"}";
            inherit address;
          }
        );
    in
    mkClass "v4" parts.right ++ mkClass "v6" parts.wrong;

  protocols = [
    {
      type = "shadowsocks";
      prefix = "out";
      build = o: {
        method = "2022-blake3-aes-128-gcm";
        password._secret = o.password.path;
        detour = "upstream";
        multiplex = {
          enabled = true;
          protocol = "h2mux";
          max_streams = 32;
          padding = true;
        }
        // lib.optionalAttrs o.brutal { brutal = brutalCfg o; };
      };
    }
    {
      type = "hysteria2";
      prefix = "hy2";
      build =
        o:
        {
          password._secret = o.password.path;
          tls = {
            enabled = true;
            alpn = [ "h3" ];
            server_name = o.tls.sni;
            certificate_path = sb.ca;
            ech = {
              enabled = true;
              config_path = o.tls.ech-config;
            };
          };
        }
        // capBandwidth o;
    }
    {
      type = "vless";
      prefix = "vless";
      build =
        o:
        {
          flow = "xtls-rprx-vision";
          packet_encoding = "xudp";
          uuid._secret = o.uuid.path;
          tls = {
            enabled = true;
            server_name = o.server-name;
            utls = {
              enabled = true;
              fingerprint = "chrome";
            };
            reality = {
              enabled = true;
              public_key = o.public-key;
              short_id._secret = o.short-id.path;
            };
          };
        }
        // lib.optionalAttrs o.brutal {
          multiplex = {
            enabled = true;
            brutal = brutalCfg o;
          };
        };
    }
  ];

  expandNode =
    {
      type,
      prefix,
      build,
    }:
    o:
    let
      base = {
        inherit type;
        server_port = o.port;
      }
      // build o;
    in
    map (
      { tag, address }:
      {
        inherit tag;
        tags = [ type ] ++ o.tags;
        config = base // {
          inherit tag;
          server = address;
        };
      }
    ) (expandAddrs prefix o);

  all = lib.concatMap (p: lib.concatMap (expandNode p) sb.outbounds.${p.type}) protocols;
in
{
  services.sing-box.settings.outbounds = lib.mkOrder 300 (map (e: e.config) all);
  yata.sing-box.tags = lib.zipAttrsWith (_: lib.concatLists) (
    map (e: lib.genAttrs e.tags (_: [ e.tag ])) all
  );
}
