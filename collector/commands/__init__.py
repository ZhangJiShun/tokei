"""App 在主刷新之外调用的查询命令：统计页、回顾页、项目足迹、额度周期详情。

这些命令不扫日志，只把采集器各工具的逐日表（`--with-days`）、账本和额度状态文件
加工成界面要的 JSON。数据入口见 inputs.py，规格见 docs/collector-spec/commands.md。
"""
