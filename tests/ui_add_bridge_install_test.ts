import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  CLOUD_HUB_URL, defaultInstallPlatform, installCommand, resolveBridgeHubUrl,
} from '../src/ui/components/settings/addBridgeInstall.ts';

test('bridge install hub URL: configured hub, then Ninjy cloud mapping, then the page origin', () => {
  assert.equal(resolveBridgeHubUrl({ configured: 'http://127.0.0.1:29481/', pageOrigin: 'http://127.0.0.1:29473' }), 'http://127.0.0.1:29481');
  assert.equal(resolveBridgeHubUrl({ pageOrigin: 'https://web.ninjy.ai' }), CLOUD_HUB_URL);
  assert.equal(resolveBridgeHubUrl({ pageOrigin: 'https://hub.example.com' }), 'https://hub.example.com');
  assert.equal(resolveBridgeHubUrl({ configured: 'javascript:alert(1)', pageOrigin: 'https://hub.example.com' }), 'https://hub.example.com');
  assert.equal(resolveBridgeHubUrl({ configured: 'not a url', pageOrigin: 'file:///x' }), '');
});

test('bridge install commands match the verified installers and quote the hub', () => {
  assert.equal(installCommand('unix', 'https://hub.brolabs.ai'), 'curl -fsSL https://install.ninjy.ai | bash -s -- --hub https://hub.brolabs.ai');
  assert.equal(installCommand('windows', 'https://hub.brolabs.ai'), "$env:HEIMDALL_HUB = 'https://hub.brolabs.ai'; irm https://install.ninjy.ai/ps1 | iex");
  assert.equal(installCommand('unix', "https://h.example/x'y"), "curl -fsSL https://install.ninjy.ai | bash -s -- --hub 'https://h.example/x'\\''y'");
  assert.equal(installCommand('windows', "https://h.example/x'y"), "$env:HEIMDALL_HUB = 'https://h.example/x''y'; irm https://install.ninjy.ai/ps1 | iex");
});

test('bridge install tab defaults to the visitor platform', () => {
  assert.equal(defaultInstallPlatform('Mozilla/5.0 (Windows NT 10.0; Win64; x64)'), 'windows');
  assert.equal(defaultInstallPlatform('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)'), 'unix');
  assert.equal(defaultInstallPlatform(''), 'unix');
});
