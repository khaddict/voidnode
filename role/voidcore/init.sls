{% import_yaml 'data/main.yaml' as data %}
{% set rev = 'main' %}
{% set secret = salt['vault'].read_secret('kv/minions/voidcore/default').secret %}
{% set revproxy_ip = data.pve.vms.revproxy.ip %}

voidcore_pkgs:
  pkg.installed:
    - pkgs:
      - git
      - python3
      - python3-venv
      - python3-pip
      - nodejs
      - npm

voidcore_repo:
  git.latest:
    - name: git@github.com:khaddict/voidcore.git
    - target: /srv/voidcore
    - rev: {{ rev }}
    - force_reset: True
    - require:
      - pkg: voidcore_pkgs

/srv/voidcore/backend/.env:
  file.managed:
    - mode: '0600'
    - user: voidcore
    - group: voidcore
    - show_changes: False
    - contents: |
        VOIDCORE_SECRET={{ secret }}
        VOIDCORE_DB_PATH=data/khaddict.db
        VOIDCORE_SECURE_COOKIE=1
    - require:
      - git: voidcore_repo
      - user: voidcore_user

voidcore_venv:
  cmd.run:
    - name: python3 -m venv /srv/voidcore/backend/venv
    - creates: /srv/voidcore/backend/venv/bin/python
    - require:
      - pkg: voidcore_pkgs
      - git: voidcore_repo

voidcore_pip:
  cmd.run:
    - name: /srv/voidcore/backend/venv/bin/pip install -r requirements.txt
    - cwd: /srv/voidcore/backend
    - onchanges:
      - git: voidcore_repo
      - cmd: voidcore_venv

voidcore_frontend_build:
  cmd.run:
    - name: npm ci && npm run build
    - cwd: /srv/voidcore/frontend
    - onchanges:
      - git: voidcore_repo
    - require:
      - pkg: voidcore_pkgs

voidcore_user:
  user.present:
    - name: voidcore
    - system: True
    - createhome: False
    - shell: /usr/sbin/nologin

/srv/voidcore/backend/data:
  file.directory:
    - user: voidcore
    - group: voidcore
    - mode: '0700'
    - require:
      - git: voidcore_repo
      - user: voidcore_user

/usr/local/sbin/voidcore-firewall.sh:
  file.managed:
    - source: salt://role/voidcore/files/voidcore-firewall.sh
    - mode: '0755'
    - user: root
    - group: root
    - template: jinja
    - context:
        revproxy_ip: {{ revproxy_ip }}
        port: 8020

/etc/systemd/system/voidcore-firewall.service:
  file.managed:
    - source: salt://role/voidcore/files/voidcore-firewall.service
    - mode: '0644'
    - user: root
    - group: root

voidcore_firewall:
  service.running:
    - name: voidcore-firewall
    - enable: True
    - require:
      - module: voidcore_daemon_reload
    - watch:
      - file: /usr/local/sbin/voidcore-firewall.sh
      - file: /etc/systemd/system/voidcore-firewall.service

/etc/systemd/system/voidcore.service:
  file.managed:
    - source: salt://role/voidcore/files/voidcore.service
    - mode: '0644'
    - user: root
    - group: root
    - template: jinja
    - context:
        revproxy_ip: {{ revproxy_ip }}

voidcore_daemon_reload:
  module.run:
    - name: service.systemctl_reload
    - onchanges:
      - file: /etc/systemd/system/voidcore.service
      - file: /etc/systemd/system/voidcore-firewall.service

voidcore:
  service.running:
    - enable: True
    - require:
      - module: voidcore_daemon_reload
      - service: voidcore_firewall
      - user: voidcore_user
      - file: /srv/voidcore/backend/data
    - watch:
      - file: /etc/systemd/system/voidcore.service
      - file: /srv/voidcore/backend/.env
      - cmd: voidcore_pip
