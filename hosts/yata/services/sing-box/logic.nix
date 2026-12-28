{
  lib,
  config,
  ...
}:
let
  cfg = config.yata.sing-box;
  tags = cfg.tags;
  drifting = tags.drifting or [ ];

  trackerDomains = [
    "myanonamouse.net"
    "animebytes.tv"
    "gazellegames.net"
  ];
  directDomains = [ "strem.fun" ];
  directNgDomains = [
    "real-debrid.com"
    "torbox.app"
  ];
  directNgRegexes = [ ".+\\.tb-cdn\\..+" ];
  hy2Domains = [
    "easynews.com"
    "news.eweka.nl"
  ];
in
{
  services.sing-box.settings = {
    dns.rules = [
      {
        # Strip HTTPS/SVCB records (ECHConfig) so TPROXY sniff sees plaintext SNI for split-routed domains
        domain_suffix = trackerDomains ++ directDomains ++ directNgDomains ++ hy2Domains;
        domain_regex = directNgRegexes;
        query_type = [ "HTTPS" ];
        action = "predefined";
      }
    ];
    outbounds = lib.mkOrder 200 [
      {
        tag = "sele";
        type = "selector";
        outbounds = [
          "out"
          "out-all"
          "hy2-out"
          "drifting"
          "upstream"
        ];
        default = "out";
        interrupt_exist_connections = true;
      }
      {
        tag = "out";
        type = "urltest";
        outbounds = tags.shadowsocks;
        interval = "2m";
        interrupt_exist_connections = true;
      }
      {
        tag = "out-all";
        type = "selector";
        outbounds = lib.subtractLists drifting (tags.shadowsocks ++ tags.hysteria2 ++ tags.vless);
        interrupt_exist_connections = true;
      }
      {
        tag = "trackers";
        type = "selector";
        outbounds = [
          "out"
          "direct"
        ]
        ++ tags.shadowsocks;
        default = "out";
      }
      {
        tag = "direct-ng";
        type = "selector";
        outbounds = [
          "out-all"
          "direct"
        ];
        default = "direct";
      }
      {
        tag = "hy2-out";
        type = "selector";
        outbounds = lib.subtractLists drifting tags.hysteria2;
        interrupt_exist_connections = true;
      }
      {
        tag = "drifting";
        type = "selector";
        outbounds = drifting;
        interrupt_exist_connections = true;
      }
    ];

    route = {
      rules = [
        {
          inbound = "hy2";
          outbound = "hy2-out";
        }
        {
          # tailscale
          ip_cidr = [
            "100.64.0.0/10"
            "fd7a:115c:a1e0::/48"
          ];
          outbound = "direct";
        }
        {
          ip_is_private = true;
          outbound = "direct";
        }
        {
          # fixed-ip/direct for VPN restricted trackers
          domain_suffix = trackerDomains;
          outbound = "trackers";
        }
        {
          domain_suffix = directDomains;
          outbound = "direct";
        }
        {
          domain_regex = directNgRegexes;
          domain_suffix = directNgDomains;
          outbound = "direct-ng";
        }
        {
          # high volume traffic
          domain_suffix = hy2Domains;
          outbound = "hy2-out";
        }
        {
          # dot has to out
          port = 853;
          outbound = "out";
        }
      ];
      final = "sele";
    };
  };
}
