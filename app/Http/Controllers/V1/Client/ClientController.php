<?php

namespace App\Http\Controllers\V1\Client;

use App\Http\Controllers\Controller;
use App\Protocols\Clash;
use App\Protocols\ClashMeta;
use App\Protocols\ClashNyanpasu;
use App\Protocols\ClashVerge;
use App\Protocols\General;
use App\Protocols\Singbox\Singbox;
use App\Protocols\Singbox\SingboxOld;
use App\Services\ServerService;
use App\Services\UserService;
use App\Utils\Helper;
use Illuminate\Http\Request;

class ClientController extends Controller
{
    public function subscribe(Request $request)
    {
        $flag = $request->input('flag')
            ?? ($_SERVER['HTTP_USER_AGENT'] ?? '');
        $flag = strtolower($flag);
        $user = $request->user;
        // account not expired and is not banned.
        $userService = new UserService();
        if ($userService->isAvailable($user)) {
            $serverService = new ServerService();
            $servers = $serverService->getAvailableServers($user);
            $protocol = null;
            if ($flag) {
                // 识别 sing-box 与 LkzBox 客户端：直接走新版 Singbox 订阅（含 flowtls 三模与 hysteria v1/v2），
                // 避免落入仅支持旧协议的 Clash/通用分支导致 flowtls 节点被过滤。
                $isSingboxFamily = strpos($flag, 'sing') !== false || strpos($flag, 'lkzbox') !== false;
                if (!$isSingboxFamily) {
                    $this->setSubscribeInfoToServers($servers, $user);
                    foreach (array_reverse(glob(app_path('Protocols') . '/*.php')) as $file) {
                        $file = 'App\\Protocols\\' . basename($file, '.php');
                        if (strpos($flag, get_class_vars($file)['flag']) !== false) {
                            $protocol = $file;
                            break;
                        }
                    }
                }
                if ($protocol === null && $isSingboxFamily) {
                    $version = null;
                    if (preg_match('/sing-box\s+([0-9.]+)/i', $flag, $matches)) {
                        $version = $matches[1];
                    }
                    // LkzBox 固定内置 FlowTLS sing-box 1.14+，直接返回新版格式；
                    // 其余 sing-box 客户端改用 version_compare 避免字符串比较误判（如 1.9.0 >= 1.12.0）。
                    if (strpos($flag, 'lkzbox') !== false || (!is_null($version) && version_compare($version, '1.12.0', '>='))) {
                        $protocol = Singbox::class;
                    } else {
                        $protocol = SingboxOld::class;
                    }
                }
            }

            $allowInsecureWithoutPin = in_array($protocol, [
                Clash::class, ClashMeta::class, ClashNyanpasu::class, ClashVerge::class,
                Singbox::class, SingboxOld::class,
            ], true);
            foreach ($servers as $key => $server) {
                $type = $server['type'] === 'v2node' ? $server['protocol'] : $server['type'];
                if ($type === 'shadowsocks' || (int)($server['tls'] ?? 1) !== 1) {
                    continue;
                }

                $tlsSettings = $server['tls_settings'] ?? $server['tlsSettings'] ?? [];
                $pcs = $tlsSettings['pinned_peer_cert_sha256'] ?? '';
                $hasPin = is_string($pcs) && trim($pcs) !== '';
                $remoteTls = $server['type'] === 'v2node' && ($tlsSettings['cert_mode'] ?? null) === 'remote';
                if (!$hasPin && !($allowInsecureWithoutPin && $remoteTls)) {
                    continue;
                }

                $fingerprint = Helper::getTlsCertificateFingerprint($server);
                if ($fingerprint !== null) {
                    $tlsSettings['pinned_peer_cert_sha256'] = $fingerprint;
                }
                // Keep self-signed nodes usable on clients without certificate pinning.
                $tlsSettings['allow_insecure'] = 1;
                if ($type === 'vmess') {
                    $tlsSettings['allowInsecure'] = 1;
                }
                $servers[$key]['tls_settings'] = $tlsSettings;
                foreach (['allow_insecure', 'insecure'] as $flagName) {
                    if (array_key_exists($flagName, $server)) {
                        $servers[$key][$flagName] = 1;
                    }
                }
            }

            $protocol = $protocol ?? General::class;
            return (new $protocol($user, $servers))->handle();
        }
    }

    private function setSubscribeInfoToServers(&$servers, $user)
    {
        if (!isset($servers[0])) return;
        if (!(int)config('v2board.show_info_to_server_enable', 0)) return;
        $useTraffic = $user['u'] + $user['d'];
        $totalTraffic = $user['transfer_enable'];
        $remainingTraffic = Helper::trafficConvert($totalTraffic - $useTraffic);
        $expiredDate = $user['expired_at'] ? date('Y-m-d', $user['expired_at']) : '长期有效';
        $userService = new UserService();
        $resetDay = $userService->getResetDay($user);
        array_unshift($servers, array_merge($servers[0], [
            'name' => "套餐到期：{$expiredDate}",
        ]));
        if ($resetDay) {
            array_unshift($servers, array_merge($servers[0], [
                'name' => "距离下次重置剩余：{$resetDay} 天",
            ]));
        }
        array_unshift($servers, array_merge($servers[0], [
            'name' => "剩余流量：{$remainingTraffic}",
        ]));
    }
}
