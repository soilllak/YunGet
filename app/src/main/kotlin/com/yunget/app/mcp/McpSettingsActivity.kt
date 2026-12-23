package com.yunget.app.mcp

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.os.Bundle
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast

class McpSettingsActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val pad = (24 * resources.displayMetrics.density).toInt()
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(pad, pad, pad, pad) }
        val info = TextView(this).apply { textSize = 16f }
        fun refresh() { info.text = "云取 MCP（Eta X 调用时自动拉起，空闲自停）\n\n地址：\n${McpConfig.URL}\n\nBearer Token：\n${McpConfig.token(this)}\n\n在 Eta X 的 MCP 设置里添加服务器，填上面地址和 Token，协议选自动/旧版均可。" }
        refresh(); root.addView(info)
        root.addView(Button(this).apply { text = "复制地址"; setOnClickListener { copy(McpConfig.URL) } })
        root.addView(Button(this).apply { text = "复制 Token"; setOnClickListener { copy(McpConfig.token(this@McpSettingsActivity)) } })
        root.addView(Button(this).apply { text = "重置 Token"; setOnClickListener { McpConfig.resetToken(this@McpSettingsActivity); refresh() } })
        setContentView(root)
    }
    private fun copy(s: String) {
        getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("yunget-mcp", s))
        Toast.makeText(this, "已复制", Toast.LENGTH_SHORT).show()
    }
}
