<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;

/**
 * FlowTLS 节点。
 *
 * 与 ServerAnytls 同一形状：只多几个 FlowTLS 特有的字段
 * （带宽协商、SNI、可选的 ISN 标记）。
 *
 * 注意这里**没有 password 字段**：FlowTLS 的凭据是「每个用户一条」，
 * 用用户自己的 uuid（与 hysteria2 / anytls 完全一致），
 * 面板不保存节点级密码 —— 否则所有用户共用一条凭据，计费与限速就废了。
 */
class ServerFlowtls extends Model
{
    protected $table = 'v2_server_flowtls';
    protected $dateFormat = 'U';
    protected $guarded = ['id'];
    protected $casts = [
        'created_at' => 'timestamp',
        'updated_at' => 'timestamp',
        'group_id' => 'array',
        'route_id' => 'array',
        'tags' => 'array'
    ];
}
