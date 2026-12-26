#include "../../lib/tomlc17/tomlc17.h"
#include <assert.h>
#include <string.h>

// The result owns every node until toml_free. No packed pointer reaches the parser.
static_assert(sizeof(toml_result_t) <= 320);
static_assert(sizeof(toml_datum_t) <= 64);
static_assert(sizeof(((toml_result_t*)0)->errmsg) == 200);

int32_t shim_toml_parse(
    const uint8_t* src, int32_t len, const uint8_t* name, void* owner, void* root, void* error)
{
  const toml_result_t result = toml_parse_named((const char*)src, len, (const char*)name);
  memcpy(owner, &result, sizeof(result));
  if (!result.ok) {
    memcpy(error, result.errmsg, sizeof(result.errmsg));
    return -1;
  }
  memcpy(root, &result.toptab, sizeof(result.toptab));
  return result.toptab.u.tab.size;
}

void shim_toml_free(const void* owner)
{
  toml_result_t result;
  memcpy(&result, owner, sizeof(result));
  toml_free(result);
}

int32_t shim_toml_child(
    const void* container, int32_t index, void* out, void* meta, void* key, int32_t capacity)
{
  toml_datum_t parent;
  memcpy(&parent, container, sizeof(parent));
  const toml_datum_t* node;
  int32_t len = 0;
  if (parent.type == TOML_TABLE && index >= 0 && index < parent.u.tab.size) {
    len = parent.u.tab.len[index];
    if (len > capacity) return -1;
    memcpy(key, parent.u.tab.key[index], len);
    node = &parent.u.tab.value[index];
  } else if (parent.type == TOML_ARRAY && index >= 0 && index < parent.u.arr.size) {
    node = &parent.u.arr.elem[index];
  } else {
    return -1;
  }
  const int32_t count = node->type == TOML_TABLE ? node->u.tab.size
      : node->type == TOML_ARRAY
      ? node->u.arr.size
      : 0;
  const int32_t fields[] = { node->type, node->lineno, node->colno, count };
  memcpy(meta, fields, sizeof(fields));
  memcpy(out, node, sizeof(*node));
  return len;
}

int32_t shim_toml_string(const void* src, void* dst, int32_t capacity)
{
  toml_datum_t node;
  memcpy(&node, src, sizeof(node));
  if (node.type != TOML_STRING || node.u.str.len > capacity) return -1;
  if (node.u.str.len) memcpy(dst, node.u.str.ptr, node.u.str.len);
  return node.u.str.len;
}

int64_t shim_toml_integer(const void* src)
{
  toml_datum_t node;
  memcpy(&node, src, sizeof(node));
  return node.type == TOML_INT64 ? node.u.int64 : 0;
}
