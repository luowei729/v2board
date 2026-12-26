<?php

namespace App\Http\Controllers\V1\Admin\Server;

use App\Http\Controllers\Controller;
use App\Models\ServerFlowtls;
use Illuminate\Http\Request;

/**
 * FlowTLS 节点后台管理。
 *
 * 刻意与 AnyTLSController 保持同构（相同的动作、相同的错误文案），
 * 这样前端与运维习惯都不需要重新学习，代码评审也只需看字段差异。
 */
class FlowtlsController extends Controller
{
    public function save(Request $request)
    {
        $params = $request->validate([
            'show' => '',
            'name' => 'required',
            'group_id' => 'required|array',
            'route_id' => 'nullable|array',
            'parent_id' => 'nullable|integer',
            'host' => 'required',
            'port' => 'required',
            'server_port' => 'required',
            'tags' => 'nullable|array',
            'rate' => 'required|numeric',
            // SNI 用于伪 ClientHello 外观（tsubasa 内层不再使用 QUIC/TLS 证书）。
            'server_name' => 'nullable',
            // 传输伪装模式：tcptls（默认 FakeTCP+TLS）/ h3（QUIC/HTTP3 + SNI）/ udp（无 QUIC 特征纯加密 UDP）。
            // 服务端默认同端口同时支持三模，此字段控制订阅下发给客户端的默认模式，用户也可手动切换。
            'transport' => 'nullable|in:tcptls,h3,udp',
            // 保留字段兼容旧前端/数据库；tsubasa 内层不再校验内层 TLS 证书（外层 AEAD 鉴权），默认 1。
            'insecure' => 'nullable|in:0,1',
            // up_mbps 作为可选发送速率上限（0/留空表示由 tsubasa cc 自动探测真实带宽）；
            // down_mbps 仅作旧配置兼容保留。
            'up_mbps' => 'nullable|integer|min:0',
            'down_mbps' => 'nullable|integer|min:0',
            // ISN 标记留空表示「按每条密码自动派生」，这是推荐值。
            // 填了就必须是 1..65535：0 在协议层表示「未配置」。
            'isn_mark' => 'nullable|integer|min:1|max:65535',
        ]);

        if ($request->input('id')) {
            $server = ServerFlowtls::find($request->input('id'));
            if (!$server) {
                abort(500, '服务器不存在');
            }
            try {
                $server->update($params);
            } catch (\Exception $e) {
                abort(500, '保存失败');
            }
            return response([
                'data' => true
            ]);
        }

        if (!ServerFlowtls::create($params)) {
            abort(500, '创建失败');
        }

        return response([
            'data' => true
        ]);
    }

    public function drop(Request $request)
    {
        if ($request->input('id')) {
            $server = ServerFlowtls::find($request->input('id'));
            if (!$server) {
                abort(500, '节点ID不存在');
            }
        }
        return response([
            'data' => $server->delete()
        ]);
    }

    public function update(Request $request)
    {
        $request->validate([
            'show' => 'in:0,1'
        ], [
            'show.in' => '显示状态格式不正确'
        ]);
        $params = $request->only([
            'show',
        ]);

        $server = ServerFlowtls::find($request->input('id'));

        if (!$server) {
            abort(500, '该服务器不存在');
        }
        try {
            $server->update($params);
        } catch (\Exception $e) {
            abort(500, '保存失败');
        }

        return response([
            'data' => true
        ]);
    }

    public function copy(Request $request)
    {
        $server = ServerFlowtls::find($request->input('id'));
        if (!$server) {
            abort(500, '服务器不存在');
        }
        // 复制出来的节点默认隐藏：与其它协议一致，避免重复节点立刻挤进订阅。
        $server->show = 0;
        if (!ServerFlowtls::create($server->toArray())) {
            abort(500, '复制失败');
        }

        return response([
            'data' => true
        ]);
    }
}
