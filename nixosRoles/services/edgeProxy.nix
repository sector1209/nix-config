# Role module for edge proxy

{
  lib,
  config,
  self,
  secrets,
  ...
}:
let

  roleName = "edgeProxy";

  # Get all hosts from flake
  allHosts = self.nixosConfigurations;

  # Filter for hosts with virtualHosts defined
  hostsWithVHostsF = n: v: v.config.roles.${roleName}.virtualHosts != { };
  hostsWithVHosts = lib.filterAttrs hostsWithVHostsF allHosts;

  # Filter for only virtualHosts attrset
  enabledVHostsF =
    name: host: lib.filterAttrs (n: v: (n != "")) host.config.roles.${roleName}.virtualHosts;
  virtualHosts = lib.concatMapAttrs enabledVHostsF hostsWithVHosts;

  # List unique listen ports across all virtualHosts
  listenPorts = lib.unique (lib.mapAttrsToList (n: v: v.listen.port) virtualHosts);

  # Duplicate detection
  # Flatten to a list of { host, name } for every virtualHost defined on every host
  hostVHostNamePairs = lib.concatMap (
    host:
    builtins.map (name: {
      inherit host name;
    }) (builtins.attrNames hostsWithVHosts.${host}.config.roles.${roleName}.virtualHosts)
  ) (builtins.attrNames hostsWithVHosts);

  # Group into { name = [ host1 host2 ... ]; }
  vHostNameToHosts = lib.foldl' (
    acc: pair: acc // { ${pair.name} = (acc.${pair.name} or [ ]) ++ [ pair.host ]; }
  ) { } hostVHostNamePairs;

  # Keep only names claimed by more than one host
  duplicateVHosts = lib.filterAttrs (name: hosts: builtins.length hosts > 1) vHostNameToHosts;

  # Split virtualHosts by SNI routing
  sniHosts = lib.filterAttrs (_: v: v.sni) virtualHosts;
  tcpHosts = lib.filterAttrs (_: v: !v.sni) virtualHosts;

  portsOf = vhosts: lib.mapAttrsToList (_: v: v.listen.port) vhosts;
  sniPorts = lib.unique (portsOf sniHosts);

  sniServer = lib.optionalString (sniHosts != { }) ''
    server {
      ${lib.concatMapStringsSep "\n  " (p: "listen ${toString p}; listen [::]:${toString p};") sniPorts}
      ssl_preread on;
      proxy_pass $https_backend;
      proxy_protocol on;
      proxy_connect_timeout 5s;
      proxy_timeout 10s;
    }
  '';

  tcpServers = lib.concatLines (
    lib.mapAttrsToList (_: v: ''
      server {
        listen ${toString v.listen.port};
        listen [::]:${toString v.listen.port};
        proxy_pass ${upstreamName v.destination};
        proxy_connect_timeout 5s;
        proxy_timeout 10m;
      }
    '') tcpHosts
  );

  # NGINX's resolver ignores search domains, so qualify bare hostnames
  # IPs, FQDNs and localhost pass through unchanged
  qualify =
    destination:
    let
      m = builtins.match "([^.:]+):([0-9]+)" destination;
    in
    if m == null || builtins.head m == "localhost" then
      destination
    else
      "${builtins.head m}.${secrets.tailnetDomain}:${builtins.elemAt m 1}";

  upstreamName = destination: "${lib.replaceStrings [ ":" ] [ "" ] destination}_upstream";

  # Make a list pairing virtualHost to destination
  mapList = lib.mapAttrsToList (
    name: value:
    "  ${name}  ${
        if value.useUpstream then upstreamName value.destination else qualify value.destination
      };"
  ) sniHosts;

  # Make the map of SRI destination to backend
  mkMap = lib.concatLines (
    [
      "map $ssl_preread_server_name $https_backend {"
      "  default  127.0.0.1:1;" # unknown SNI: refuse
    ]
    ++ mapList
    ++ [ "}" ]
  );

  # One upstream block per unique destination that uses one
  upstreamDestinations = lib.unique (
    lib.mapAttrsToList (_: v: v.destination) (
      lib.filterAttrs (_: v: v.useUpstream || !v.sni) virtualHosts
    )
  );

  mkUpstreamBlocks = lib.concatMapStringsSep "\n" (destination: ''
    upstream ${upstreamName destination} {
      zone ${upstreamName destination} 64k;
      server ${qualify destination} resolve;
    }
  '') upstreamDestinations;

in
{

  options = {
    roles.${roleName} = {
      enable = lib.mkEnableOption "enables ${roleName} role";
      virtualHosts = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule (
            { ... }:
            {
              options = {
                destination = lib.mkOption {
                  type = lib.types.str;
                  description = ''
                    Backend target the connection is proxied to. Include the port.
                  '';
                  example = "host:1234";
                };
                listen.port = lib.mkOption {
                  type = lib.types.port;
                  default = 443;
                  description = ''
                    Port number to listen on. If unset defaults to 443.
                    Connections on 443 automatically use server block configuration with proxy-protocol.
                  '';
                  example = 80;
                };
                useUpstream = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                  description = ''
                    Proxy to the upstream server instead of the destination.
                  '';
                };
                sni = lib.mkOption {
                  type = lib.types.bool;
                  default = true;
                  description = ''
                    Route by TLS SNI. Disable for plain TCP forwarding.
                  '';
                };
              };
            }
          )
        );
      };
    };
  };

  config = lib.mkIf config.roles.${roleName}.enable {

    assertions =
      lib.mapAttrsToList (name: hosts: {
        assertion = false;
        message = ''
          roles.edgeProxy.virtualHosts."${name}" is defined on multiple hosts: ${lib.concatStringsSep ", " hosts}.
          Only one definition can be active; destinations would otherwise be silently merged with one host's value overwriting the other's.
        '';
      }) duplicateVHosts
      ++ [
        {
          assertion = lib.allUnique (portsOf tcpHosts ++ sniPorts);
          message = "edgeProxy: each non-SNI entry needs a port of its own.";
        }
      ];

    networking.firewall.allowedTCPPorts = listenPorts;

    services.nginx = {
      enable = true;

      streamConfig = ''
        # MagicDNS, for runtime re-resolution of backends.
        resolver 100.100.100.100 valid=30s ipv6=off;
        resolver_timeout 5s;

        # How long to wait for a ClientHello before giving up.
        preread_timeout 5s;

        #---------------------------------------------------------------------
        # HTTPS / SNI-based routing
        #---------------------------------------------------------------------

        ${mkMap}

        ${mkUpstreamBlocks}

        ${sniServer}

        ${tcpServers}

      '';
    };

    # Syslogd service for writing HAProxy logs to file
    services.rsyslogd = {
      enable = true;
      extraConfig = ''
        #################
        #### MODULES ####
        #################

        # provides TCP syslog reception
        module(load="imtcp")
        input(type="imtcp" port="514")

        template(name="rawmsg" type="string" string="%msg%\n")

        # Separate Caddy logs by tag
        if $programname == 'caddy-cal' then {
          action(type="omfile" file="/var/log/remote/caddy-cal.log" template="rawmsg")
          stop
        }
        if $programname == 'caddy-blog' then {
          action(type="omfile" file="/var/log/remote/caddy-blog.log" template="rawmsg")
          stop
        }
      '';
    };

    # Rotate rsyslogd files
    services.logrotate.settings."/var/log/remote/*.log" = {
      frequency = "daily";
      maxsize = "200M";
      rotate = 7;
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
      postrotate = "systemctl kill -s HUP syslog.service";
    };

    preservation.preserveAt."/persist" = {
      directories = [
        {
          directory = "/var/lib/crowdsec";
          user = "crowdsec";
          group = "crowdsec";
          mode = "0700";
        }
        {
          directory = "/var/lib/crowdsec-firewall-bouncer-register";
        }
        "/var/lib/fail2ban"
      ];
    };

    sops.secrets."crowdsec/enroll-token" = { };

    # Configure crowdsec
    services.crowdsec = {
      enable = true;

      hub.collections = [
        "crowdsecurity/linux"
        "crowdsecurity/sshd"
        "crowdsecurity/caddy"
      ];

      settings = {
        acquisitions = [
          {
            source = "file";
            filenames = [ "/var/log/remote/caddy-cal.log" ];
            log_level = "info";
            labels = {
              type = "caddy";
            };
          }
          {
            source = "file";
            filenames = [ "/var/log/remote/caddy-blog.log" ];
            log_level = "info";
            labels = {
              type = "caddy";
            };
          }
          {
            source = "journalctl";
            journalctl_filter = [ "_SYSTEMD_UNIT=sshd.service" ];
            labels.type = "syslog";
          }
        ];

        parsers.s02Enrich =
          let
            entries = secrets.ip-whitelist;
            isCidr = lib.hasInfix "/";
          in
          [
            {
              name = "local/trusted-networks";
              description = "Trusted public IPs and internal networks";
              whitelist = {
                reason = "Trusted network";
                ip = lib.filter (e: !isCidr e) entries;
                cidr = lib.filter isCidr entries;
              };
            }
          ];

        notifications = [
          {
            type = "http";
            name = "http_default";
            log_level = "debug";
            format = ''
              {{- range $Alert := . -}}
                {{- range .Decisions -}}
                ${lib.concatStrings [
                  "{"
                  ''"metric":{''
                  ''"__name__":"cs_lapi_decision",''
                  ''"instance":"${config.networking.hostName}",''
                  ''"country":"{{$Alert.Source.Cn}}",''
                  ''"asname":"{{$Alert.Source.AsName}}",''
                  ''"asnumber":"{{$Alert.Source.AsNumber}}",''
                  ''"latitude":"{{$Alert.Source.Latitude}}",''
                  ''"longitude":"{{$Alert.Source.Longitude}}",''
                  ''"iprange":"{{$Alert.Source.Range}}",''
                  ''"scenario":"{{.Scenario}}",''
                  ''"type":"{{.Type}}",''
                  ''"duration":"{{.Duration}}",''
                  ''"scope":"{{.Scope}}",''
                  ''"ip":"{{.Value}}"''
                  "},"
                  ''"values": [1],''
                  ''"timestamps":[{{now|unixEpoch}}000]''
                  "}"
                ]}
                {{- end }}
              {{- end -}}
            '';
            url = "http://metrics:8428/api/v1/import";
            method = "POST";
            headers = {
              Content-Type = "application/json";
            };
          }
        ];

        profiles = [
          {
            name = "default_ip_remediation";
            filters = [
              "Alert.Remediation == true && Alert.GetScope() == 'Ip'"
            ];
            decisions = [
              {
                duration = "4h";
                type = "ban";
              }
            ];
            duration_expr = "Sprintf('%%dh', (GetDecisionsCount(Alert.GetValue()) + 1) * 4)";
            notifications = [ "http_default" ];
            on_success = "break";
          }
          {
            name = "default_range_remediation";
            filters = [
              "Alert.Remediation == true && Alert.GetScope() == 'Range'"
            ];
            decisions = [
              {
                duration = "4h";
                type = "ban";
              }
            ];
            duration_expr = "Sprintf('%%dh', (GetDecisionsCount(Alert.GetValue()) + 1) * 4)";
            notifications = [ "http_default" ];
            on_success = "break";
          }
        ];

        config = {
          prometheus = {
            enabled = true;
            level = "full";
            listen_addr = "0.0.0.0";
            listen_port = 6060;
          };

          api.server.online_client.credentials_path = "${config.services.crowdsec.settings.config.config_paths.data_dir}/online_api_credentials.yaml";
        };

        console = {
          enrollKeyFile = config.sops.secrets."crowdsec/enroll-token".path;
          configuration = {
            share_manual_decisions = false;
            share_tainted = true;
            share_custom = true;
            console_management = false;
            share_context = true;
          };
        };
      };
    };

    services.crowdsec-firewall-bouncer = {
      enable = true;
      settings = {
        api_url = "http://127.0.0.1:8080/";
        mode = "iptables";
      };
    };

    # Configure fail2ban
    services.fail2ban = {
      enable = true;
      ignoreIP = secrets.ip-whitelist;
      bantime-increment = {
        enable = true;
        overalljails = true;
      };
      jails = {
        cal-200.settings = {
          filter = "sites-200";
          logpath = "/var/log/remote/caddy-cal.log";
          findtime = 20;
          maxretry = 10;
          bantime = 600;
          backend = "auto";
          enabled = true;
        };
        cal-404.settings = {
          filter = "sites-404";
          logpath = "/var/log/remote/caddy-cal.log";
          findtime = 20;
          maxretry = 5;
          bantime = 600;
          backend = "auto";
          enabled = true;
        };
        blog-200.settings = {
          filter = "blog-200";
          logpath = "/var/log/remote/caddy-blog.log";
          findtime = 10;
          maxretry = 50;
          bantime = 600;
          backend = "auto";
          enabled = true;
        };
        blog-404.settings = {
          filter = "blog-404";
          logpath = "/var/log/remote/caddy-blog.log";
          findtime = 10;
          maxretry = 15;
          bantime = 600;
          backend = "auto";
          enabled = true;
        };
      };
    };

    # Configure fail2ban filters
    environment.etc = {
      "fail2ban/filter.d/sites-200.conf".text = ''
        [Definition]
        failregex   = "client_ip":"<HOST>"(.*)"status":200
        datepattern = \d+
        ignoreregex =
      '';
      "fail2ban/filter.d/sites-404.conf".text = ''
        [Definition]
        failregex   = "client_ip":"<HOST>"(.*)"status":404
        datepattern = \d+
        ignoreregex =
      '';
      "fail2ban/filter.d/blog-200.conf".text = ''
        [Definition]
        failregex   = "X-Real-Ip":\["<HOST>"\](.*)"status":200
        datepattern = \d+
        ignoreregex =
      '';
      "fail2ban/filter.d/blog-404.conf".text = ''
        [Definition]
        failregex   = "X-Real-Ip":\["<HOST>"\](.*)"status":404
        datepattern = \d+
        ignoreregex =
      '';
    };

  };
}
