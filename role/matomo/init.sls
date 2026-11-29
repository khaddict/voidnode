{% import_yaml 'data/main.yaml' as data %}

{% set _khaddict_com_commit = salt['http.query']('https://api.github.com/repos/khaddict/khaddict-com/commits/main', decode=True) %}
{% set khaddict_com_ref = _khaddict_com_commit.get('dict', {}).get('sha') %}

/opt/matomo/.well-known/security.txt:
  file.managed:
    - source: https://raw.githubusercontent.com/khaddict/khaddict-com/{{ khaddict_com_ref }}/files/matomo/security.txt
    - skip_verify: True
    - mode: '0644'
    - user: www-data
    - group: www-data
    - makedirs: True

/usr/share/keyrings/caddy-archive-keyring.gpg:
  file.managed:
    - source: salt://role/matomo/files/caddy-archive-keyring.gpg
    - mode: '0644'
    - user: root
    - group: root

/etc/apt/sources.list.d/caddy.sources:
  file.managed:
    - source: salt://role/matomo/files/caddy.sources
    - mode: '0644'
    - user: root
    - group: root
    - require:
      - file: /usr/share/keyrings/caddy-archive-keyring.gpg

caddy_pkg:
  pkg.latest:
    - name: caddy
    - refresh: True
    - require:
      - file: /etc/apt/sources.list.d/caddy.sources

/etc/caddy/Caddyfile:
  file.managed:
    - source: salt://role/matomo/files/Caddyfile
    - mode: '0644'
    - user: root
    - group: root
    - template: jinja
    - context:
        revproxy_ip: "{{ data.pve.vms.revproxy.ip }}"
    - require:
      - file: /opt/matomo/.well-known/security.txt

caddy:
  service.running:
    - enable: True
    - require:
      - pkg: caddy_pkg
      - file: /etc/caddy/Caddyfile

matomo_caddy_reload:
  cmd.run:
    - name: systemctl reload caddy
    - onchanges:
      - file: /etc/caddy/Caddyfile
    - require:
      - service: caddy
