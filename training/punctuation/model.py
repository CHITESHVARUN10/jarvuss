"""Comma's network, with its weights read from and written back to the ONNX file the app already runs."""
import numpy as np, onnx, torch
from onnx import numpy_helper
from torch import nn

LSTMS = (("onnx::LSTM_743", "onnx::LSTM_744", "onnx::LSTM_742"),
         ("onnx::LSTM_786", "onnx::LSTM_787", "onnx::LSTM_785"),
         ("onnx::LSTM_809", "onnx::LSTM_810", "onnx::LSTM_811"))
# ONNX keeps the gates as i o f c, PyTorch as i f c o.
TO_TORCH, TO_ONNX = [0, 2, 3, 1], [0, 3, 1, 2]


def gates(array, order):
    return np.concatenate([np.split(array, 4)[i] for i in order])


class Comma(nn.Module):
    def __init__(self, dropout=.3):
        super().__init__()
        self.embedding = nn.Embedding(5000, 100)
        self.convs = nn.ModuleList(nn.Conv1d(100, 100, 3, padding=1) for _ in range(3))
        self.gamma = nn.ParameterList(nn.Parameter(torch.ones(100)) for _ in range(3))
        self.beta = nn.ParameterList(nn.Parameter(torch.zeros(100)) for _ in range(3))
        self.lstm = nn.ModuleList(nn.LSTM(size, 384, batch_first=True) for size in (100, 100, 768, 768, 768))
        self.case, self.mark = nn.Linear(768, 4), nn.Linear(768, 4)
        self.drop = nn.Dropout(dropout)

    def forward(self, tokens, first, lengths):
        """`first` is where each word starts; `lengths` counts the words with both ends."""
        x = self.embedding(tokens)
        for conv, gamma, beta in zip(self.convs, self.gamma, self.beta):
            y = torch.relu(conv(x.transpose(1, 2)).transpose(1, 2)) + x
            mean = y.mean(-1, keepdim=True)
            var = ((y - mean) ** 2).mean(-1, keepdim=True)
            x = gamma * (y - mean) / torch.sqrt(var + self.eps) + beta
        x = x.gather(1, first[..., None].expand(-1, -1, x.shape[-1]))
        at = torch.arange(x.shape[1], device=x.device)[None]
        # The padding stays at the end in both directions.
        back = torch.where(at < lengths[:, None], lengths[:, None] - 1 - at, at)[..., None]
        for layer in (0, 2):
            x = self.drop(x) if layer else x
            ahead, _ = self.lstm[layer](x)
            behind, _ = self.lstm[layer + 1](x.gather(1, back.expand(-1, -1, x.shape[-1])))
            x = torch.cat([ahead, behind.gather(1, back.expand(-1, -1, 384))], -1)
        x, _ = self.lstm[4](self.drop(x))
        before = torch.cat([x[:, :1], x[:, :-1]], 1)
        after = torch.cat([x[:, 1:], x[:, -1:]], 1)
        # The last word's neighbour is the end mark, never padding.
        return self.case(self.drop(torch.cat([before, x], -1))), self.mark(self.drop(torch.cat([x, after], -1)))

    def read(self, path):
        graph = onnx.load(path).graph
        get = {i.name: numpy_helper.to_array(i) for i in graph.initializer}
        # The small number in the layer norm is a constant in the graph.
        small = [float(numpy_helper.to_array(n.attribute[0].t)) for n in graph.node if n.op_type == "Constant"
                 and n.attribute[0].t.data_type == 1 and numpy_helper.to_array(n.attribute[0].t).size == 1]
        self.eps = next(v for v in small if 0 < v < 1e-3)

        def put(target, value):
            with torch.no_grad():
                target.copy_(torch.from_numpy(np.array(value)))
        put(self.embedding.weight, get["embedding.weight"])
        for i in range(3):
            put(self.convs[i].weight, get[f"encoder.layers.{i}.conv.weight"]); put(self.convs[i].bias, get[f"encoder.layers.{i}.conv.bias"])
            put(self.gamma[i], get[f"encoder.layers.{i}.norm.gamma"]); put(self.beta[i], get[f"encoder.layers.{i}.norm.beta"])
        for n, (w, r, b) in enumerate(LSTMS):
            for side in range(get[w].shape[0]):
                lstm = self.lstm[n * 2 + side]
                put(lstm.weight_ih_l0, gates(get[w][side], TO_TORCH)); put(lstm.weight_hh_l0, gates(get[r][side], TO_TORCH))
                put(lstm.bias_ih_l0, gates(get[b][side][:1536], TO_TORCH)); put(lstm.bias_hh_l0, gates(get[b][side][1536:], TO_TORCH))
        put(self.case.weight, get["onnx::MatMul_830"].T); put(self.case.bias, get["decoder_case.bias"])
        put(self.mark.weight, get["onnx::MatMul_831"].T); put(self.mark.bias, get["decoder_punct.bias"])
        return self

    def write(self, source, path):
        """The same graph with these weights, so the app needs no change."""
        file, new = onnx.load(source), {}

        def of(tensor):
            return tensor.detach().cpu().numpy()
        new["embedding.weight"] = of(self.embedding.weight)
        for i in range(3):
            new[f"encoder.layers.{i}.conv.weight"], new[f"encoder.layers.{i}.conv.bias"] = of(self.convs[i].weight), of(self.convs[i].bias)
            new[f"encoder.layers.{i}.norm.gamma"], new[f"encoder.layers.{i}.norm.beta"] = of(self.gamma[i]), of(self.beta[i])
        for n, (w, r, b) in enumerate(LSTMS):
            sides = [self.lstm[n * 2 + s] for s in range(2 if n < 2 else 1)]
            new[w] = np.stack([gates(of(l.weight_ih_l0), TO_ONNX) for l in sides])
            new[r] = np.stack([gates(of(l.weight_hh_l0), TO_ONNX) for l in sides])
            new[b] = np.stack([np.concatenate([gates(of(l.bias_ih_l0), TO_ONNX), gates(of(l.bias_hh_l0), TO_ONNX)]) for l in sides])
        new["onnx::MatMul_830"], new["decoder_case.bias"] = of(self.case.weight).T, of(self.case.bias)
        new["onnx::MatMul_831"], new["decoder_punct.bias"] = of(self.mark.weight).T, of(self.mark.bias)
        for item in file.graph.initializer:
            value = new.pop(item.name)
            assert list(value.shape) == list(item.dims), item.name
            item.CopyFrom(numpy_helper.from_array(np.ascontiguousarray(value, dtype=np.float32), item.name))
        assert not new
        onnx.save(file, path)
