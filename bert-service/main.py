import torch
from fastapi import FastAPI
from pydantic import BaseModel
from transformers import AutoTokenizer, AutoModelForSequenceClassification
import torch.nn.functional as F
 
app = FastAPI()
 
MODEL_PATH = "./BERT"
 
# Load model once at startup
print("Loading model...")
 
tokenizer = AutoTokenizer.from_pretrained(MODEL_PATH)
model = AutoModelForSequenceClassification.from_pretrained(MODEL_PATH)
 
model.eval()
 
print("Model loaded successfully")
 
 
# Request body format
class TextRequest(BaseModel):
    text: str
 
 
@app.get("/")
def home():
    return {"message": "BERT ML Service Running"}
 
 
@app.post("/predict")
def predict(request: TextRequest):
 
    inputs = tokenizer(
        request.text,
        return_tensors="pt",
        truncation=True,
        padding=True,
        max_length=256
    )
 
    with torch.no_grad():
        outputs = model(**inputs)
 
    logits = outputs.logits
    probabilities = F.softmax(logits, dim=-1)
 
    predicted_class_id = torch.argmax(probabilities, dim=-1).item() + 1
    confidence = torch.max(probabilities).item()
 
    return {
        "predicted_class_id": predicted_class_id,
        "confidence": round(confidence, 4)
    }